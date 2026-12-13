//
//  AppNextPermissionView.swift
//  マイク／カメラ許可（TCC）: 許可はゲストごとではなく
//  ホストAppNextに紐づき全ゲスト共通。未許可／拒否済みだと
//  ゲスト側からリクエストが出ないことがあるため、ホスト側
//  から明示的にリクエストできる導線を用意する。
//

import SwiftUI
import AVFoundation

struct AppNextPermissionView: View {
    @State private var micStatus: AVAuthorizationStatus =
        AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var cameraStatus: AVAuthorizationStatus =
        AVCaptureDevice.authorizationStatus(for: .video)

    private func statusText(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .authorized:
            return "許可済み"
        case .denied:
            return "許可されていません"
        case .restricted:
            return "制限されています"
        case .notDetermined:
            return "未確認（まだ聞かれていません）"
        @unknown default:
            return "不明"
        }
    }

    private func refresh() {
        micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("マイク／カメラ許可")
                    .font(.title2.bold())
                Text("許可はアプリごとではなくAppNextに紐づき、中のアプリ全部で共通です。LINEなどの通話でマイク／カメラが使えないときは、ここで許可してください。通話アプリは本体プロセスで起動するため、許可があれば通話できる見込みです。")
                    .fixedSize(horizontal: false, vertical: true)

                GroupBox("マイク") {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("現在の状態：\(statusText(micStatus))")
                        Button("マイクの許可をリクエスト") {
                            AVCaptureDevice.requestAccess(for: .audio) { _ in
                                DispatchQueue.main.async { refresh() }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                GroupBox("カメラ") {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("現在の状態：\(statusText(cameraStatus))")
                        Button("カメラの許可をリクエスト") {
                            AVCaptureDevice.requestAccess(for: .video) { _ in
                                DispatchQueue.main.async { refresh() }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                if micStatus == .denied || cameraStatus == .denied {
                    Text("「許可しない」を選んだ後はダイアログが二度と出ません。iPadの設定 → プライバシーとセキュリティ → マイク（カメラ）→ AppNextをオンにしてください。")
                        .fixedSize(horizontal: false, vertical: true)
                    Button("iPadの設定を開く") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .buttonStyle(.bordered)
                }

                Button("状態を再確認") { refresh() }
                    .buttonStyle(.bordered)
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("マイク／カメラ許可")
        .onAppear { refresh() }
    }
}
