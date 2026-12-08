import AVFoundation
import Combine
import CoreLocation
import Foundation

/// 静音音频保活：AVAudioSession 设为 playback + 循环播放 1 秒静音 wav。
/// 配合 Info.plist 的 audio 后台模式，让 App 切后台后进程不被挂起，
/// 本地服务和 WebView 对话得以继续。注意：这只能防挂起，防不了被系统
/// jetsam 杀掉或用户手动划掉（见 STATUS.md）。
final class SilentAudioKeepAlive: ObservableObject {
    @Published var isRunning: Bool = false
    private var player: AVAudioPlayer?

    /// 内存生成的 1 秒静音 WAV（8kHz 16bit 单声道），免打包二进制资源文件
    private static let silentWavData: Data = {
        let sampleRate = 8000
        let frames = sampleRate  // 1 秒
        var data = Data()
        func appendString(_ s: String) { data.append(s.data(using: .ascii)!) }
        func appendU32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
        func appendU16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
        appendString("RIFF"); appendU32(UInt32(36 + frames * 2)); appendString("WAVE")
        appendString("fmt "); appendU32(16); appendU16(1); appendU16(1)
        appendU32(UInt32(sampleRate)); appendU32(UInt32(sampleRate * 2)); appendU16(2); appendU16(16)
        appendString("data"); appendU32(UInt32(frames * 2))
        data.append(Data(count: frames * 2))  // 全零即静音
        return data
    }()

    func start() {
        guard player == nil else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let player = try AVAudioPlayer(data: Self.silentWavData)
            player.numberOfLoops = -1  // 无限循环
            player.volume = 0
            player.prepareToPlay()
            player.play()
            self.player = player
            isRunning = true
        } catch {
            isRunning = false
        }
    }

    func stop() {
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false,
                                                       options: [.notifyOthersOnDeactivation])
        isRunning = false
    }
}

/// 定位保活（可选，默认不开）：低精度持续定位 + 允许后台更新，
/// 配合 Info.plist 的 location 后台模式，作为 audio 之外的第二条保活通道。
/// 开启会弹定位授权框，所以由用户在界面上手动开。
final class LocationKeepAlive: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var isRunning: Bool = false
    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        // 保活不需要精度，三公里级最省电
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = 100
        manager.allowsBackgroundLocationUpdates = true
        manager.pausesLocationUpdatesAutomatically = false
    }

    func start() {
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            manager.startUpdatingLocation()
            isRunning = true
        default:
            isRunning = false
        }
    }

    func stop() {
        manager.stopUpdatingLocation()
        isRunning = false
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus == .authorizedWhenInUse
            || manager.authorizationStatus == .authorizedAlways {
            manager.startUpdatingLocation()
            isRunning = true
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // 不消费位置数据，只为维持后台执行权
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // 定位失败不影响主功能，静默
    }
}
