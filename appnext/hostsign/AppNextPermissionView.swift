//
//  AppNextPermissionView.swift
//  権限（TCC）: 許可はゲストごとではなくホストAppNextに
//  紐づき全ゲスト共通。未許可／拒否済みだとゲスト側から
//  リクエストが出ないことがあるため、ホスト側から明示的に
//  リクエスト・確認できる導線を用意する。
//  壁: マルチタスク（LiveProcess拡張プロセス）ではiOS仕様で
//  マイク／カメラ／CallKitが使えない。通話アプリは本体
//  プロセスで起動する形にしてある。
//

import SwiftUI
import AVFoundation
import Photos
import CoreLocation
import UserNotifications
import Contacts
import EventKit
import CoreBluetooth
import Speech
import CoreMotion
import AppTrackingTransparency

private final class AppNextLocationRequester: NSObject,
    CLLocationManagerDelegate {
    let manager = CLLocationManager()
    var onChange: (() -> Void)?
    override init() {
        super.init()
        manager.delegate = self
    }
    func locationManagerDidChangeAuthorization(
        _ manager: CLLocationManager) {
        onChange?()
    }
}

private final class AppNextBluetoothRequester: NSObject,
    CBCentralManagerDelegate {
    var central: CBCentralManager?
    var onChange: (() -> Void)?
    func request() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: nil)
        }
        onChange?()
    }
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        onChange?()
    }
}

struct AppNextPermissionView: View {
    @State private var refreshTick = 0
    @State private var notificationStatus = "確認中"
    @StateObject private var locationRequesterHolder =
        AppNextHolder(AppNextLocationRequester())
    @StateObject private var bluetoothRequesterHolder =
        AppNextHolder(AppNextBluetoothRequester())

    private func refresh() {
        refreshTick += 1
        UNUserNotificationCenter.current()
            .getNotificationSettings { settings in
                DispatchQueue.main.async {
                    switch settings.authorizationStatus {
                    case .authorized, .provisional, .ephemeral:
                        notificationStatus = "許可済み"
                    case .denied:
                        notificationStatus = "許可されていません"
                    case .notDetermined:
                        notificationStatus = "未確認（まだ聞かれていません）"
                    @unknown default:
                        notificationStatus = "不明"
                    }
                }
            }
    }

    private func avText(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .authorized: return "許可済み"
        case .denied: return "許可されていません"
        case .restricted: return "制限されています"
        case .notDetermined: return "未確認（まだ聞かれていません）"
        @unknown default: return "不明"
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("権限（マイク／カメラ等）")
                    .font(.title2.bold())
                Text("許可はアプリごとではなくAppNextに紐づき、中のアプリ全部に引き継がれます。使えない機能があるときは、ここで許可してください。「許可しない」を選んだ後はダイアログが二度と出ないため、その場合はiPadの設定 → プライバシーとセキュリティ → 各項目 → AppNextをオンにしてください。")
                    .fixedSize(horizontal: false, vertical: true)
                Text("注意：マルチタスク起動のアプリではiOSの仕様でマイク／カメラが使えません。通話アプリ（LINE等）は自動で本体起動になります。それ以外のアプリでマイク／カメラが要るときは、そのアプリの設定でマルチタスクをオフにしてください。")
                    .fixedSize(horizontal: false, vertical: true)

                row("マイク",
                    avText(AVCaptureDevice.authorizationStatus(for: .audio))) {
                    AVCaptureDevice.requestAccess(for: .audio) { _ in
                        DispatchQueue.main.async { refresh() }
                    }
                }
                row("カメラ",
                    avText(AVCaptureDevice.authorizationStatus(for: .video))) {
                    AVCaptureDevice.requestAccess(for: .video) { _ in
                        DispatchQueue.main.async { refresh() }
                    }
                }
                row("写真", photoText) {
                    PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in
                        DispatchQueue.main.async { refresh() }
                    }
                }
                row("位置情報", locationText) {
                    locationRequesterHolder.value.onChange = { refresh() }
                    locationRequesterHolder.value.manager
                        .requestWhenInUseAuthorization()
                    refresh()
                }
                row("通知", notificationStatus) {
                    UNUserNotificationCenter.current()
                        .requestAuthorization(options: [.alert, .badge, .sound]) { _, _ in
                            DispatchQueue.main.async { refresh() }
                        }
                }
                row("連絡先", contactsText) {
                    CNContactStore().requestAccess(for: .contacts) { _, _ in
                        DispatchQueue.main.async { refresh() }
                    }
                }
                row("カレンダー", eventText(.event)) {
                    if #available(iOS 17.0, *) {
                        EKEventStore().requestFullAccessToEvents { _, _ in
                            DispatchQueue.main.async { refresh() }
                        }
                    } else {
                        EKEventStore().requestAccess(to: .event) { _, _ in
                            DispatchQueue.main.async { refresh() }
                        }
                    }
                }
                row("リマインダー", eventText(.reminder)) {
                    if #available(iOS 17.0, *) {
                        EKEventStore().requestFullAccessToReminders { _, _ in
                            DispatchQueue.main.async { refresh() }
                        }
                    } else {
                        EKEventStore().requestAccess(to: .reminder) { _, _ in
                            DispatchQueue.main.async { refresh() }
                        }
                    }
                }
                row("Bluetooth", bluetoothText) {
                    bluetoothRequesterHolder.value.onChange = { refresh() }
                    bluetoothRequesterHolder.value.request()
                    refresh()
                }
                row("音声認識", speechText) {
                    SFSpeechRecognizer.requestAuthorization { _ in
                        DispatchQueue.main.async { refresh() }
                    }
                }
                row("モーションとフィットネス", motionText) {
                    CMMotionActivityManager().queryActivityStarting(
                        from: Date(), to: Date(), to: .main) { _, _ in
                        refresh()
                    }
                }
                row("トラッキング", trackingText) {
                    ATTrackingManager.requestTrackingAuthorization { _ in
                        DispatchQueue.main.async { refresh() }
                    }
                }
                row("ローカルネットワーク",
                    "アプリが初めて使うときにダイアログが出ます") {
                    // No direct request API; guidance only.
                    refresh()
                }

                Button("iPadの設定を開く") {
                    if let url = URL(
                        string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .buttonStyle(.bordered)
                Button("状態を再確認") { refresh() }
                    .buttonStyle(.bordered)
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .id(refreshTick)
        }
        .navigationTitle("権限")
        .onAppear { refresh() }
    }

    private func row(_ title: String, _ status: String,
                     action: @escaping () -> Void) -> some View {
        GroupBox(title) {
            VStack(alignment: .leading, spacing: 10) {
                Text("現在の状態：\(status)")
                    .fixedSize(horizontal: false, vertical: true)
                Button("\(title)の許可をリクエスト", action: action)
                    .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var photoText: String {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized, .limited: return "許可済み"
        case .denied: return "許可されていません"
        case .restricted: return "制限されています"
        case .notDetermined: return "未確認（まだ聞かれていません）"
        @unknown default: return "不明"
        }
    }

    private var locationText: String {
        switch locationRequesterHolder.value.manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse: return "許可済み"
        case .denied: return "許可されていません"
        case .restricted: return "制限されています"
        case .notDetermined: return "未確認（まだ聞かれていません）"
        @unknown default: return "不明"
        }
    }

    private var contactsText: String {
        if #available(iOS 18.0, *),
           CNContactStore.authorizationStatus(for: .contacts) == .limited {
            return "許可済み"
        }
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized: return "許可済み"
        case .denied: return "許可されていません"
        case .restricted: return "制限されています"
        case .notDetermined: return "未確認（まだ聞かれていません）"
        @unknown default: return "不明"
        }
    }

    private func eventText(_ type: EKEntityType) -> String {
        if #available(iOS 17.0, *) {
            let status = EKEventStore.authorizationStatus(for: type)
            if status == .fullAccess || status == .writeOnly {
                return "許可済み"
            }
        }
        switch EKEventStore.authorizationStatus(for: type) {
        case .authorized: return "許可済み"
        case .denied: return "許可されていません"
        case .restricted: return "制限されています"
        case .notDetermined: return "未確認（まだ聞かれていません）"
        @unknown default: return "不明"
        }
    }

    private var bluetoothText: String {
        switch CBCentralManager.authorization {
        case .allowedAlways: return "許可済み"
        case .denied: return "許可されていません"
        case .restricted: return "制限されています"
        case .notDetermined: return "未確認（まだ聞かれていません）"
        @unknown default: return "不明"
        }
    }

    private var speechText: String {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return "許可済み"
        case .denied: return "許可されていません"
        case .restricted: return "制限されています"
        case .notDetermined: return "未確認（まだ聞かれていません）"
        @unknown default: return "不明"
        }
    }

    private var motionText: String {
        switch CMMotionActivityManager.authorizationStatus() {
        case .authorized: return "許可済み"
        case .denied: return "許可されていません"
        case .restricted: return "制限されています"
        case .notDetermined: return "未確認（まだ聞かれていません）"
        @unknown default: return "不明"
        }
    }

    private var trackingText: String {
        switch ATTrackingManager.trackingAuthorizationStatus {
        case .authorized: return "許可済み"
        case .denied: return "許可されていません"
        case .restricted: return "制限されています"
        case .notDetermined: return "未確認（まだ聞かれていません）"
        @unknown default: return "不明"
        }
    }
}

private final class AppNextHolder<T>: ObservableObject {
    let value: T
    init(_ value: T) { self.value = value }
}
