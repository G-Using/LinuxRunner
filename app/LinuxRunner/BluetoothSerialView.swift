import SwiftUI

/// Bluetooth LE serial links for Arduino/ESP32-class boards, exposed to Linux
/// as /dev/ttyBLE0-3. iOS offers apps no generic USB host access, so this and
/// Wi-Fi are the connections that genuinely work; see EmbeddedCompatibilityView.
struct BluetoothSerialView: View {
    @State private var state = "unknown"
    @State private var discovered: [[String: Any]] = []
    @State private var links: [[String: Any]] = []
    @State private var saved: [[String: Any]] = []
    @State private var scanning = false
    @State private var showAll = false
    private let bridge = LRBLESerial.shared()

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(LinearGradient(colors: [.cyan, .blue], startPoint: .topLeading, endPoint: .bottomTrailing)).frame(width: 40, height: 40)
                        .overlay(Image(systemName: "dot.radiowaves.left.and.right").foregroundColor(.white))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("蓝牙串口").font(.headline)
                        Text(stateText).font(.caption).foregroundColor(state == "poweredOn" ? .secondary : .orange)
                    }
                    Spacer()
                    Button(scanning ? "停止" : "Scan") { scanning ? bridge.stopScan() : bridge.startScan() }.buttonStyle(.bordered)
                }
            } footer: {
                Text("每块开发板映射为一个 Linux 串口（/dev/ttyBLE0-3）。兼容 ESP32 Nordic UART、HM-10/CC254x、Microchip RN4870/BM70、u-blox、Ezurio（Laird）、DFRobot Bluno 与 Telit 模块，也支持带一个可写特征和一个通知特征的自定义固件。断开后会在同一端口自动重连。")
            }
            if !links.isEmpty {
                Section("Linux 串口") {
                    ForEach(links.indices, id: \.self) { i in
                        let link = links[i]
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Circle().fill(color(link["state"] as? String)).frame(width: 8, height: 8)
                                Text(link["path"] as? String ?? "").font(.system(.body, design: .monospaced).weight(.semibold))
                                Spacer()
                                Text((link["state"] as? String ?? "").capitalized).font(.caption).foregroundColor(.secondary)
                            }
                            Text("\(link["name"] as? String ?? "") · \(link["profile"] as? String ?? "")").font(.caption)
                            Text("Received \(bytes(link["rx"])) · Sent \(bytes(link["tx"]))").font(.caption2).foregroundColor(.secondary)
                            if let error = link["error"] as? String, !error.isEmpty { Text(error).font(.caption2).foregroundColor(.orange) }
                        }
                        .swipeActions { Button("断开连接", role: .destructive) { bridge.disconnectSlot(link["slot"] as? Int ?? -1) } }
                        .contextMenu {
                            if link["state"] as? String != "connected" { Button("Reconnect") { _ = bridge.connect(link["id"] as? String ?? "") } }
                            Button("断开连接", role: .destructive) { bridge.disconnectSlot(link["slot"] as? Int ?? -1) }
                        }
                    }
                    Text("在 Linux 终端中：picocom -b 115200 /dev/ttyBLE0，或 pyserial serial.Serial(\"/dev/ttyBLE0\")。波特率参数会被接受，但 BLE 会忽略它；串口速率由开发板固件决定。").font(.caption).foregroundColor(.secondary)
                }
            }
            let savedRows = saved.filter { s in !links.contains { ($0["id"] as? String) == (s["id"] as? String) } }
            if !savedRows.isEmpty {
                Section {
                    ForEach(savedRows.indices, id: \.self) { i in
                        let device = savedRows[i]
                        Button { _ = bridge.connect(device["id"] as? String ?? "") } label: {
                            HStack {
                                Image(systemName: "clock.arrow.circlepath").foregroundColor(.accentColor).frame(width: 24)
                                VStack(alignment: .leading) {
                                    Text(device["name"] as? String ?? "").foregroundColor(.primary)
                                    Text((device["profile"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Serial").font(.caption).foregroundColor(.secondary)
                                }
                                Spacer()
                                Text("连接").font(.caption.weight(.semibold)).foregroundColor(.accentColor)
                            }
                        }
                        .swipeActions { Button("忽略", role: .destructive) { bridge.forgetDevice(device["id"] as? String ?? "") } }
                    }
                } header: { Text("已保存的开发板") } footer: { Text("之前连接过的开发板。在范围内时轻点即可连接，无需扫描。滑动可移除。") }
            }
            Section {
                let rows = discovered.filter { showAll || ($0["serial"] as? Bool ?? false) }
                if rows.isEmpty { Text(scanning ? "正在搜索开发板…" : "点按「扫描」查找附近开发板").foregroundColor(.secondary) }
                ForEach(rows.indices, id: \.self) { i in
                    let device = rows[i]
                    Button { _ = bridge.connect(device["id"] as? String ?? "") } label: {
                        HStack {
                            Image(systemName: (device["serial"] as? Bool ?? false) ? "cpu" : "antenna.radiowaves.left.and.right").foregroundColor(.accentColor).frame(width: 24)
                            VStack(alignment: .leading) {
                                Text(device["name"] as? String ?? "").foregroundColor(.primary)
                                Text((device["profile"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "未广播串口服务").font(.caption).foregroundColor(.secondary)
                            }
                            Spacer()
                            Text("\((device["rssi"] as? NSNumber)?.intValue ?? 0) dBm").font(.caption2).foregroundColor(.secondary)
                        }
                    }
                }
                Toggle("显示所有已命名设备（自定义固件）", isOn: $showAll).font(.footnote)
            } header: { Text("附近设备") } footer: {
                Text("自定义固件通常不广播服务。连接时会先查找已知串口服务，再查找任意「可写 + 通知」特征对。")
            }
            Section { NavigationLink(destination: EmbeddedCompatibilityView()) { Label("嵌入式开发可用方案", systemImage: "checklist") } }
        }
        .navigationTitle("蓝牙串口")
        .onAppear { refresh() }
        .onDisappear { bridge.stopScan() }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LRBLESerialChanged"))) { _ in refresh() }
    }
    private var stateText: String {
        switch state {
        case "poweredOn": return scanning ? "Scanning" : "Ready"
        case "poweredOff": return "Bluetooth is off. Turn it on in Control Center."
        case "unauthorized": return "Bluetooth access is off for LinuxRunner. Allow it in iOS Settings › Privacy › Bluetooth."
        case "unsupported": return "This device does not support Bluetooth LE."
        default: return "点按「扫描」启动蓝牙"
        }
    }
    private func refresh() { state = bridge.bluetoothState; scanning = bridge.scanning; discovered = bridge.discovered; links = bridge.links; saved = bridge.saved }
    private func color(_ s: String?) -> Color { s == "connected" ? .green : (s == "connecting" || s == "discovering") ? .orange : .red }
    private func bytes(_ v: Any?) -> String { ByteCountFormatter.string(fromByteCount: (v as? NSNumber)?.int64Value ?? 0, countStyle: .binary) }
}

/// Honest compatibility matrix for Arduino/ESP32-style work on iPhone/iPad.
struct EmbeddedCompatibilityView: View {
    private struct Entry: Identifiable { let id = UUID(); let name, status, detail: String; let level: Int } // 2 works, 1 partial, 0 not possible
    private let entries: [Entry] = [
        Entry(name: "Bluetooth LE 串口（ESP32、HM-10、RN4870、u-blox、Ezurio、Bluno、Telit、自定义固件）", status: "Supported", detail: "Appears as /dev/ttyBLE0-3: terminal programs, pyserial, arduino-cli monitor. Any firmware with one writable and one notifying characteristic works; dropped links reconnect on the same port. Throughput is BLE-limited (typically a few KB/s). Tested with a physical board: not yet.", level: 2),
        Entry(name: "Wi-Fi: OTA upload (ArduinoOTA, espota.py), telnet/RFC2217 serial bridges, MQTT, HTTP", status: "Supported", detail: "Uses Linux networking directly. pyserial accepts socket:// and rfc2217:// URLs; PlatformIO and arduino-cli support OTA upload to network ports.", level: 2),
        Entry(name: "编译草图（arduino-cli、PlatformIO、esp-idf）", status: "Partial", detail: "The ARM64 Linux toolchains run in LinuxRunner's interpreter; builds are slow. Install from the App Store (arduino-cli, PlatformIO Core, esptool).", level: 1),
        Entry(name: "USB serial through a USB-MIDI adapter (Raspberry Pi Pico, ESP32-S2/S3, Leonardo/Micro, Teensy)", status: "Supported", detail: "Boards with native USB run LinuxRunner's serial-over-MIDI firmware once (flashed from a computer) and appear as /dev/ttyMIDI0-3, with baud rate and DTR/RTS passed to the adapter. iOS supports USB MIDI for every app without special permission. App side tested on the Mac; with a physical adapter: not yet.", level: 2),
        Entry(name: "通过 USB-MIDI 适配器刷写开发板（esptool、avrdude）", status: "Partial", detail: "The adapter mirrors DTR/RTS on two GPIOs wired to the target's reset and boot pins (EN/IO0 on ESP32, RESET on AVR), the auto-reset circuit USB serial boards use. Not yet tested with hardware.", level: 1),
        Entry(name: "直插 USB 串口芯片（CH340、CP210x、FTDI、原生 USB CDC-ACM）", status: "不可行", detail: "iOS 不允许普通应用直接访问这些 USB 主机芯片。DriverKit USB 驱动需要 Apple 逐案授予的权限，且仅可在 Apple 芯片的 iPad 上运行。请在手机与开发板之间使用 USB-MIDI 适配器。", level: 0),
        Entry(name: "Classic Bluetooth serial (HC-05/HC-06, ESP32 BluetoothSerial SPP)", status: "不可行", detail: "iOS 仅向 MFi 认证配件开放传统蓝牙 SPP", level: 0),
        Entry(name: "MFi 配件（External Accessory）", status: "不可用", detail: "Requires accessories certified for a protocol named by the app; development boards are not.", level: 0),
    ]
    var body: some View {
        List {
            ForEach(entries) { e in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .top) {
                        Image(systemName: e.level == 2 ? "checkmark.circle.fill" : e.level == 1 ? "circle.lefthalf.filled" : "xmark.circle.fill")
                            .foregroundColor(e.level == 2 ? .green : e.level == 1 ? .orange : .red)
                        Text(e.name).font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(e.status).font(.caption).foregroundColor(.secondary)
                    }
                    Text(e.detail).font(.caption).foregroundColor(.secondary)
                }.padding(.vertical, 2)
            }
        }.navigationTitle("嵌入式开发")
    }
}

/// USB serial through a USB-MIDI adapter (CoreMIDI, no entitlement): boards or
/// adapters running LinuxRunner's serial-over-MIDI firmware become /dev/ttyMIDI0-3.
struct USBSerialView: View {
    @State private var links: [[String: Any]] = []
    @State private var devices: [[String: Any]] = []
    private let bridge = LRMIDISerial.shared()
    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(LinearGradient(colors: [.orange, .red], startPoint: .topLeading, endPoint: .bottomTrailing)).frame(width: 40, height: 40)
                        .overlay(Image(systemName: "cable.connector").foregroundColor(.white))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("USB 串口适配器").font(.headline)
                        Text(links.isEmpty ? "未连接适配器" : "\(links.count) connected").font(.caption).foregroundColor(.secondary)
                    }
                    Spacer()
                    Button("重新扫描") { bridge.rescan() }.buttonStyle(.bordered)
                }
            } footer: {
                Text("iPhone 和 iPad 无法直接打开 Arduino 或 ESP32 开发板上的 USB 串口芯片。运行 LinuxRunner「串口 over MIDI」固件的原生 USB 开发板（Raspberry Pi Pico、ESP32-S2/S3、Arduino Leonardo/Micro、Teensy）可通过 iOS 内置 USB MIDI 支持连接，作为独立串口，或作为其他开发板的适配器（含用于烧录的复位线路）。")
            }
            Section("Linux 串口") {
                if links.isEmpty { Text("用 USB 线连接适配器（USB-C，或 Lightning 配 Apple 相机转换器）。").foregroundColor(.secondary) }
                ForEach(links.indices, id: \.self) { i in
                    let link = links[i]
                    VStack(alignment: .leading, spacing: 4) {
                        HStack { Circle().fill(Color.green).frame(width: 8, height: 8)
                            Text(link["path"] as? String ?? "").font(.system(.body, design: .monospaced).weight(.semibold)); Spacer()
                            Text("\((link["baud"] as? NSNumber)?.intValue ?? 0) baud").font(.caption).foregroundColor(.secondary) }
                        Text("\(link["name"] as? String ?? "") · firmware v\((link["version"] as? NSNumber)?.intValue ?? 0)").font(.caption)
                        Text("Received \(ByteCountFormatter.string(fromByteCount: (link["rx"] as? NSNumber)?.int64Value ?? 0, countStyle: .binary)) · Sent \(ByteCountFormatter.string(fromByteCount: (link["tx"] as? NSNumber)?.int64Value ?? 0, countStyle: .binary))").font(.caption2).foregroundColor(.secondary)
                    }
                }
                if !links.isEmpty { Text("picocom -b 115200 /dev/ttyMIDI0 · esptool.py --port /dev/ttyMIDI0 flash_id · arduino-cli monitor -p /dev/ttyMIDI0").font(.caption.monospaced()).foregroundColor(.secondary) }
            }
            Section("iOS 识别到的 USB MIDI 设备") {
                if devices.isEmpty { Text("无").foregroundColor(.secondary) }
                ForEach(devices.indices, id: \.self) { i in
                    HStack { Text(devices[i]["name"] as? String ?? ""); Spacer(); Text((devices[i]["adapter"] as? Bool ?? false) ? "串口适配器" : "MIDI only").font(.caption).foregroundColor(.secondary) }
                }
            }
        }
        .navigationTitle("USB 串口")
        .onAppear { bridge.start(); refresh() }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LRMIDISerialChanged"))) { _ in refresh() }
    }
    private func refresh() { links = bridge.links; devices = bridge.devices }
}
