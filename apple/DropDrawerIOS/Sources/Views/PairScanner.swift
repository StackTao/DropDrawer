@preconcurrency import AVFoundation
import SwiftUI

struct PairScanner: UIViewControllerRepresentable {
    let finish: (URL?) -> Void

    func makeUIViewController(context: Context) -> UINavigationController {
        let camera = PairCamera()
        camera.finish = finish
        return UINavigationController(rootViewController: camera)
    }

    func updateUIViewController(_ controller: UINavigationController, context: Context) {}
}

final class PairCamera: UIViewController, @preconcurrency AVCaptureMetadataOutputObjectsDelegate {
    var finish: ((URL?) -> Void)?
    private let session = AVCaptureSession()
    private let cameraQueue = DispatchQueue(label: "com.dropdrawer.pair-camera")
    private lazy var preview = AVCaptureVideoPreviewLayer(session: session)

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "扫描登录二维码")
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
            self?.finish?(nil)
        })
        view.backgroundColor = .systemBackground
        preview.videoGravity = .resizeAspectFill
        view.layer.addSublayer(preview)
        Task {
            let output = AVCaptureMetadataOutput()
            guard await AVCaptureDevice.requestAccess(for: .video),
                  let camera = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: camera),
                  session.canAddInput(input), session.canAddOutput(output) else {
                let message = UILabel(frame: view.bounds.insetBy(dx: 24, dy: 0))
                message.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                message.textAlignment = .center
                message.numberOfLines = 0
                message.text = String(localized: "无法使用相机，请输入 6 位配对码。")
                view.addSubview(message)
                return
            }
            session.addInput(input)
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            if view.window != nil { cameraQueue.async { [session] in session.startRunning() } }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !session.inputs.isEmpty { cameraQueue.async { [session] in session.startRunning() } }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview.frame = view.bounds
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        cameraQueue.async { [session] in session.stopRunning() }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard let code = objects.first as? AVMetadataMachineReadableCodeObject,
              let raw = code.stringValue, let url = URL(string: raw),
              url.scheme == "dropdrawer", url.host == "pair" else { return }
        finish?(url)
        finish = nil
    }
}
