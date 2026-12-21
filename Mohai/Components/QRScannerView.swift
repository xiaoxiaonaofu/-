import SwiftUI
import AVFoundation
import PhotosUI
import Vision
import UIKit

/// 扫码导入书源：相机扫码 / 相册识别，回调原始字符串。
struct QRImportView: View {
    var onCode: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var auth = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var torchOn = false
    @State private var pickerItem: PhotosPickerItem?
    @State private var message: String?

    var body: some View {
        NavigationStack {
            ZStack {
                if auth == .denied || auth == .restricted {
                    VStack(spacing: 16) {
                        Image(systemName: "camera.slash").font(.largeTitle)
                        Text("相机权限被拒绝，无法扫码导入书源。")
                            .multilineTextAlignment(.center)
                        Button("去设置") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                        .buttonStyle(PressableProminentButtonStyle())
                    }
                    .padding(32)
                } else {
                    QRScannerView(torchOn: $torchOn) { code in
                        onCode(code)
                        dismiss()
                    }
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(.white, lineWidth: 3)
                        .frame(width: 240, height: 240)
                    VStack {
                        Spacer()
                        if let message {
                            Text(message).foregroundStyle(.white)
                                .padding(8)
                                .background(.black.opacity(0.6),
                                            in: RoundedRectangle(cornerRadius: 8))
                        }
                        Text("对准书源二维码").foregroundStyle(.white)
                            .padding(.bottom, 90)
                    }
                }
            }
            .background(.black)
            .navigationTitle("扫码导入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        torchOn.toggle()
                    } label: {
                        Image(systemName: torchOn
                              ? "flashlight.on.fill" : "flashlight.off.fill")
                    }
                }
                ToolbarItem(placement: .bottomBar) {
                    PhotosPicker(selection: $pickerItem, matching: .images) {
                        Label("从相册选", systemImage: "photo.on.rectangle")
                    }
                }
            }
            .onAppear {
                if auth == .notDetermined {
                    AVCaptureDevice.requestAccess(for: .video) { granted in
                        DispatchQueue.main.async {
                            auth = granted ? .authorized : .denied
                        }
                    }
                }
            }
            .onChange(of: pickerItem) { _, item in
                guard let item else { return }
                Task {
                    guard let data = try? await item.loadTransferable(
                            type: Data.self),
                          let image = UIImage(data: data),
                          let cg = image.cgImage else {
                        message = "这张图里没找到二维码"
                        return
                    }
                    let request = VNDetectBarcodesRequest()
                    request.symbologies = [.qr]
                    let handler = VNImageRequestHandler(cgImage: cg)
                    try? handler.perform([request])
                    if let code = request.results?.first?
                        .payloadStringValue, !code.isEmpty {
                        onCode(code)
                        dismiss()
                    } else {
                        message = "这张图里没找到二维码"
                    }
                }
            }
        }
    }
}

struct QRScannerView: UIViewRepresentable {
    @Binding var torchOn: Bool
    var onCode: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    func makeUIView(context: Context) -> UIView {
        let view = PreviewView()
        view.backgroundColor = .black
        let session = AVCaptureSession()
        context.coordinator.session = session
        guard let device = AVCaptureDevice.default(
                .builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else { return view }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return view }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(
            context.coordinator, queue: .main)
        output.metadataObjectTypes = [.qr]
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.previewLayer = preview
        view.layer.addSublayer(preview)
        DispatchQueue.global(qos: .userInitiated).async {
            session.startRunning()
        }
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        guard let device = AVCaptureDevice.default(
                .builtInWideAngleCamera, for: .video, position: .back),
              device.hasTorch,
              (try? device.lockForConfiguration()) != nil else { return }
        device.torchMode = torchOn ? .on : .off
        device.unlockForConfiguration()
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        let session = coordinator.session
        DispatchQueue.global(qos: .userInitiated).async {
            session?.stopRunning()
        }
    }

    final class PreviewView: UIView {
        var previewLayer: AVCaptureVideoPreviewLayer?
        override func layoutSubviews() {
            super.layoutSubviews()
            previewLayer?.frame = bounds
        }
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        var session: AVCaptureSession?
        private var fired = false
        let onCode: (String) -> Void
        init(onCode: @escaping (String) -> Void) { self.onCode = onCode }

        func metadataOutput(_ output: AVCaptureMetadataOutput,
                            didOutput metadataObjects: [AVMetadataObject],
                            from connection: AVCaptureConnection) {
            guard !fired,
                  let obj = metadataObjects.first
                    as? AVMetadataMachineReadableCodeObject,
                  let code = obj.stringValue, !code.isEmpty else { return }
            fired = true
            let session = session
            DispatchQueue.global(qos: .userInitiated).async {
                session?.stopRunning()
            }
            onCode(code)
        }
    }
}
