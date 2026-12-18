//
//  ConnectionManager.swift
//  HeadunitPad
//
//  Wi-Fi-only Android Auto connection lifecycle for iOS 12.
//

import Foundation
import AVFoundation
import Network
import UIKit

enum ConnectionState: Equatable {
    case disconnected
    case discovering
    case waitingForWirelessHelper
    case connecting
    case handshaking
    case running
    case disconnecting
    case error(String)

    var description: String {
        switch self {
        case .disconnected: return "연결 안 됨"
        case .discovering: return "기기 검색 중..."
        case .waitingForWirelessHelper: return "무선 연결 대기 중..."
        case .connecting: return "연결 중..."
        case .handshaking: return "Android Auto 인증 중..."
        case .running: return "연결됨"
        case .disconnecting: return "연결 해제 중..."
        case .error(let message): return "오류: \(message)"
        }
    }
}

protocol ConnectionManagerDelegate: AnyObject {
    func connectionManager(_ manager: ConnectionManager, didChangeState state: ConnectionState)
    func connectionManager(_ manager: ConnectionManager, didUpdateStatus status: String)
    func connectionManager(_ manager: ConnectionManager, didDiscoverDevice device: DiscoveredDevice)
    func connectionManager(_ manager: ConnectionManager, didReceiveVideoData data: Data)
    func connectionManager(_ manager: ConnectionManager, didReceiveAudioData data: Data, on channel: UInt8)
}

final class ConnectionManager {
    weak var delegate: ConnectionManagerDelegate?

    private let discovery = Discovery()
    private let tcpHandler = TcpHandler()
    private let wirelessHelperServer = WirelessHelperServer()
    private let microphoneCapture = MicrophoneCapture()
    private let locationCapture = LocationCapture()
    private var aapTransport: AapTransport?
    private var reconnectWorkItem: DispatchWorkItem?
    private let reconnectDelay: TimeInterval = 2.0
    private var isUserInitiatedDisconnect = false
    private var hasTriggeredWirelessHelper = false
    private var hasReceivedAaMediaMetadata = false

    private(set) var state: ConnectionState = .disconnected {
        didSet {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.delegate?.connectionManager(self, didChangeState: self.state)
            }
        }
    }

    private(set) var discoveredDevices: [DiscoveredDevice] = []
    private(set) var connectedDevice: DiscoveredDevice?
    private(set) var statusDetail = "연결할 준비가 되었습니다"

    init() {
        discovery.delegate = self
        wirelessHelperServer.delegate = self
        installAapTransport()
        microphoneCapture.onPCMData = { [weak self] data in
            self?.aapTransport?.sendMicrophoneAudioData(data)
        }
        locationCapture.onLocation = { [weak self] location in
            self?.aapTransport?.sendLocationUpdate(location)
        }
        NowPlayingCoordinator.shared.onRemoteCommand = { [weak self] command in
            self?.sendRemoteMediaCommand(command)
        }
    }

    func requestLocationPermissionIfNeeded() {
        guard ProjectionSettings.gpsSource == .ipad else { return }
        guard ProjectionSettings.supportsCellularIpad() else { return }
        locationCapture.requestPermissionIfNeeded()
    }

    func startDiscovery() {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        isUserInitiatedDisconnect = false

        switch state {
        case .disconnected, .error, .waitingForWirelessHelper:
            break
        default:
            return
        }

        discoveredDevices.removeAll()
        hasTriggeredWirelessHelper = false
        state = .discovering

        switch ProjectionSettings.connectionMode {
        case .auto:
            updateStatus("Wi-Fi에서 Android Auto 서버를 검색하고 있습니다...")
            wirelessHelperServer.start()
            discovery.startScan(ports: [Discovery.launcherPort, Discovery.headunitPort])
        case .wirelessHelper:
            updateStatus("무선 도우미 연결을 기다리고 있습니다...")
            wirelessHelperServer.start()
            discovery.startScan(ports: [Discovery.launcherPort])
        case .directHeadunit:
            updateStatus("Android Auto 서버를 검색하고 있습니다...")
            wirelessHelperServer.stop()
            discovery.startScan(ports: [Discovery.headunitPort])
        }
    }

    func stopDiscovery() {
        discovery.stopScan()
        wirelessHelperServer.stop()
        if state == .discovering || state == .waitingForWirelessHelper {
            state = .disconnected
            updateStatus("연결할 준비가 되었습니다")
        }
    }

    func connect(to device: DiscoveredDevice) {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        isUserInitiatedDisconnect = false
        let preparedConnection = discovery.takePreparedConnection(ip: device.ip, port: device.port)
        discovery.stopScan()
        wirelessHelperServer.stop()
        state = .connecting
        connectedDevice = device
        updateStatus("\(device.displayName) 연결 중...")
        installAapTransport()
        aapTransport?.configurePeer(host: device.ip, port: device.port)
        if let preparedConnection = preparedConnection {
            tcpHandler.adoptConnection(preparedConnection, host: device.ip, port: device.port)
        } else {
            tcpHandler.connect(host: device.ip, port: device.port)
        }
    }

    func connect(to ip: String, port: UInt16 = 5277) {
        connect(to: DiscoveredDevice(ip: ip, port: port, name: nil))
    }

    func disconnect() {
        isUserInitiatedDisconnect = true
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        NowPlayingCoordinator.shared.deactivate()
        microphoneCapture.stop()
        locationCapture.stop()
        discovery.stopScan()
        wirelessHelperServer.stop()
        state = .disconnecting
        tcpHandler.disconnect()
        aapTransport = nil
        connectedDevice = nil
        state = .disconnected
        updateStatus("연결이 해제되었습니다")
        installAapTransport()
    }

    func send(_ data: Data) {
        guard state == .running else { return }
        aapTransport?.send(message: AapMessage(channel: 0, flags: 0, type: 0, payload: data))
    }

    func sendTouchEvent(x: Int, y: Int, action: TouchAction) {
        guard state == .running else { return }
        aapTransport?.sendTouchEvent(x: x, y: y, action: action)
    }

    func sendTouchEvent(pointers: [(id: Int, x: Int, y: Int)], action: TouchAction, actionIndex: Int) {
        guard state == .running else { return }
        aapTransport?.sendTouchEvent(pointers: pointers, action: action, actionIndex: actionIndex)
    }

    func requestVideoRecovery() {
        guard state == .running else { return }
        aapTransport?.requestVideoRecovery()
    }

    func requestVideoRecoveryForNewDisplay() {
        guard state == .running else { return }
        aapTransport?.requestVideoRecoveryForNewDisplay()
    }

    func sendRemoteMediaCommand(_ command: RemoteMediaCommand) {
        guard state == .running else { return }
        let keyCode: Int
        switch command {
        case .play: keyCode = 126
        case .pause: keyCode = 127
        case .playPause: keyCode = 85
        case .next: keyCode = 87
        case .previous: keyCode = 88
        case .stop: keyCode = 86
        }
        aapTransport?.sendMediaKeyEvent(keyCode: keyCode)
    }

    func diagnosticLines() -> [String] {
        let device = connectedDevice
        return [
            "연결 상태: \(state.description)",
            "상태 설명: \(statusDetail)",
            "연결 방식: Wi-Fi",
            "연결 모드: \(ProjectionSettings.connectionMode.title)",
            "자동 재연결: \(ProjectionSettings.autoReconnect ? "켜짐" : "꺼짐")",
            "로컬 IP: \(localIPv4Address() ?? "확인 불가")",
            "검색된 서버: \(discoveredDevices.count)",
            "무선 도우미 호출: \(hasTriggeredWirelessHelper ? "예" : "아니오")",
            "연결 기기: \(device?.displayName ?? "없음")",
            "연결 주소: \(device.map { "\($0.ip):\($0.port)" } ?? "없음")"
        ] + (aapTransport?.videoDiagnosticLines() ?? [])
    }

    private func installAapTransport() {
        let transport = AapTransport(connection: tcpHandler, handshakeProfile: .network)
        transport.delegate = self
        aapTransport = transport
    }

    private func updateStatus(_ status: String) {
        statusDetail = status
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.delegate?.connectionManager(self, didUpdateStatus: status)
        }
    }

    private func scheduleReconnectIfNeeded(reason: String) {
        guard ProjectionSettings.autoReconnect, !isUserInitiatedDisconnect, reconnectWorkItem == nil else { return }
        updateStatus("\(reason). 잠시 후 다시 연결합니다...")
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.reconnectWorkItem = nil
            switch self.state {
            case .disconnected, .waitingForWirelessHelper, .error:
                self.startDiscovery()
            default:
                break
            }
        }
        reconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + reconnectDelay, execute: work)
    }

    private func localIPv4Address() -> String? {
        var addressList: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addressList) == 0 else { return nil }
        defer { freeifaddrs(addressList) }

        var current = addressList
        while let item = current {
            defer { current = item.pointee.ifa_next }
            let name = String(cString: item.pointee.ifa_name)
            guard name == "en0" || name == "en1",
                  let socketAddress = item.pointee.ifa_addr,
                  socketAddress.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(socketAddress, socklen_t(socketAddress.pointee.sa_len),
                                     &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            if result == 0 { return String(cString: host) }
        }
        return nil
    }
}

extension ConnectionManager: DiscoveryDelegate {
    func discoveryDidFindDevice(_ device: DiscoveredDevice) {
        if device.port == Discovery.launcherPort {
            hasTriggeredWirelessHelper = true
            updateStatus("휴대폰 무선 도우미를 실행했습니다. 휴대폰 연결을 기다립니다...")
            return
        }
        if !discoveredDevices.contains(device) {
            discoveredDevices.append(device)
            updateStatus("Android Auto 서버 발견: \(device.ip):\(device.port)")
            delegate?.connectionManager(self, didDiscoverDevice: device)
        }
    }

    func discoveryDidFinish() {
        guard state == .discovering else { return }
        if !discoveredDevices.isEmpty {
            state = .disconnected
            updateStatus("Android Auto 서버 \(discoveredDevices.count)개를 찾았습니다")
            return
        }
        switch ProjectionSettings.connectionMode {
        case .wirelessHelper:
            state = .waitingForWirelessHelper
            updateStatus("휴대폰에서 무선 도우미를 실행해 주세요")
            scheduleReconnectIfNeeded(reason: "무선 서버 대기 중")
        case .auto:
            state = .waitingForWirelessHelper
            updateStatus("서버가 없습니다. 무선 도우미 연결을 기다립니다...")
            scheduleReconnectIfNeeded(reason: "서버 검색 실패")
        case .directHeadunit:
            state = .disconnected
            updateStatus("서버를 찾지 못했습니다")
            scheduleReconnectIfNeeded(reason: "기기 검색 실패")
        }
    }

    func discoveryDidFail(_ error: Error) {
        state = .error(error.localizedDescription)
        updateStatus("네트워크 검색 실패: \(error.localizedDescription)")
        scheduleReconnectIfNeeded(reason: "네트워크 검색 실패")
    }
}

extension ConnectionManager: WirelessHelperServerDelegate {
    func wirelessHelperServer(_ server: WirelessHelperServer, didAccept connection: NWConnection, remoteHost: String?) {
        switch state {
        case .discovering, .waitingForWirelessHelper, .disconnected, .error:
            break
        default:
            connection.cancel()
            return
        }
        discovery.stopScan()
        wirelessHelperServer.stop()
        state = .connecting
        let host = remoteHost ?? "Wireless Helper"
        connectedDevice = DiscoveredDevice(ip: host, port: WirelessHelperServer.port, name: "무선 도우미")
        updateStatus("무선 도우미 연결됨. Android Auto를 시작합니다...")
        installAapTransport()
        aapTransport?.configurePeer(host: host, port: WirelessHelperServer.port)
        tcpHandler.acceptConnection(connection, host: host, port: WirelessHelperServer.port)
    }

    func wirelessHelperServer(_ server: WirelessHelperServer, didFail error: Error) {
        if state == .discovering {
            state = .error(error.localizedDescription)
            updateStatus("무선 연결 대기 실패: \(error.localizedDescription)")
            scheduleReconnectIfNeeded(reason: "무선 연결 대기 실패")
        }
    }
}

extension ConnectionManager: AapTransportDelegate {
    func aapTransport(_ transport: AapTransport, didRequestMicrophoneCapture isOpen: Bool) {
        if isOpen {
            microphoneCapture.start(sampleRate: 16_000, channels: 1)
        } else {
            microphoneCapture.stop()
        }
    }

    func aapTransport(_ transport: AapTransport, didRequestLocationUpdates isEnabled: Bool) {
        if isEnabled { locationCapture.start() } else { locationCapture.stop() }
    }

    func aapTransport(_ transport: AapTransport, didReceiveVideoData data: Data) {
        delegate?.connectionManager(self, didReceiveVideoData: data)
    }

    func aapTransport(_ transport: AapTransport, didReceiveAudioData data: Data, on channel: UInt8) {
        delegate?.connectionManager(self, didReceiveAudioData: data, on: channel)
    }

    func aapTransport(_ transport: AapTransport, didReceiveMediaMetadata metadata: AapMediaMetadata) {
        hasReceivedAaMediaMetadata = true
        let title = metadata.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = metadata.artist?.trimmingCharacters(in: .whitespacesAndNewlines)
        let album = metadata.album?.trimmingCharacters(in: .whitespacesAndNewlines)
        NowPlayingCoordinator.shared.updateMetadata(
            NowPlayingMetadata(
                title: title?.isEmpty == false ? title! : "Android Auto",
                artist: artist?.isEmpty == false ? artist! : "알 수 없는 아티스트",
                album: album?.isEmpty == false ? album! : "Android Auto",
                durationSeconds: metadata.durationSeconds,
                artworkImage: metadata.albumArt.flatMap { UIImage(data: $0) }
            )
        )
    }

    func aapTransport(_ transport: AapTransport, didReceivePlaybackStatus status: AapPlaybackStatus) {
        let isPlaying = status.state != .paused && status.state != .stopped
        if !hasReceivedAaMediaMetadata,
           let source = status.mediaSource?.trimmingCharacters(in: .whitespacesAndNewlines),
           !source.isEmpty {
            NowPlayingCoordinator.shared.updateMetadata(
                NowPlayingMetadata(title: source, artist: "Android Auto", album: "Projection",
                                   durationSeconds: nil, artworkImage: nil)
            )
        }
        NowPlayingCoordinator.shared.updatePlaybackState(
            NowPlayingPlaybackState(isPlaying: isPlaying, elapsedSeconds: status.playbackSeconds ?? 0)
        )
    }

    func aapTransport(_ transport: AapTransport, didChangeState transportState: AapTransportState) {
        guard transport === aapTransport else { return }
        switch transportState {
        case .running:
            NowPlayingCoordinator.shared.activate()
            state = .running
            updateStatus("Android Auto 무선 연결 완료")
        case .error(let message):
            NowPlayingCoordinator.shared.deactivate()
            microphoneCapture.stop()
            locationCapture.stop()
            state = .error(message)
            updateStatus("Android Auto 오류: \(message)")
            scheduleReconnectIfNeeded(reason: "Android Auto 연결 오류")
        case .waitingForVersion, .versionSent, .tlsHandshaking, .authenticating,
             .authenticatingComplete, .binding:
            state = .handshaking
            updateStatus("Android Auto 보안 연결을 설정하고 있습니다...")
        case .idle:
            break
        }
    }

    func aapTransportDidDisconnect(_ transport: AapTransport) {
        guard transport === aapTransport else { return }
        aapTransport = nil
        NowPlayingCoordinator.shared.deactivate()
        microphoneCapture.stop()
        locationCapture.stop()
        connectedDevice = nil
        state = .disconnected
        updateStatus("Android Auto 연결이 끊겼습니다")
        installAapTransport()
        scheduleReconnectIfNeeded(reason: "연결 끊김")
    }
}
