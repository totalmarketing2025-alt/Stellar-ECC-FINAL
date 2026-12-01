import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
  private let appGroup = "group.ecc.stellar.app"
  private let maxFileBytes = 8 * 1024 * 1024
  private let lock = NSLock()
  private var pendingItems: [[String: String]] = []
  private var didProcessItems = false
  private let statusLabel = UILabel()

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = UIColor(red: 0.08, green: 0.07, blue: 0.14, alpha: 1)
    statusLabel.text = "Preparing shared content for Stellar ECC…"
    statusLabel.textColor = .white
    statusLabel.textAlignment = .center
    statusLabel.numberOfLines = 0
    statusLabel.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(statusLabel)
    NSLayoutConstraint.activate([
      statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
      statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
      statusLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
    ])
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    guard !didProcessItems else { return }
    didProcessItems = true
    stageSharedItems()
  }

  private func stageSharedItems() {
    guard let container = FileManager.default.containerURL(
      forSecurityApplicationGroupIdentifier: appGroup
    ) else {
      finish(with: "Stellar sharing is not configured on this device.")
      return
    }
    let directory = container.appendingPathComponent("PendingShares", isDirectory: true)
    do {
      try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: true,
        attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
      )
    } catch {
      finish(with: "Could not prepare the shared files.")
      return
    }

    let extensionItems = extensionContext?.inputItems.compactMap { $0 as? NSExtensionItem } ?? []
    let providers = extensionItems.flatMap { $0.attachments ?? [] }
    let group = DispatchGroup()

    for provider in providers.prefix(8) {
      if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
        group.enter()
        provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) {
          [weak self] item, _ in
          defer { group.leave() }
          guard let text = item as? String, !text.isEmpty,
                text.utf8.count <= 16 * 1024 else { return }
          self?.append(["name": "Shared text", "mimeType": "text/plain", "text": text])
        }
        continue
      }

      if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
        group.enter()
        provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) {
          [weak self] item, _ in
          defer { group.leave() }
          let url = item as? URL ?? (item as? NSURL).map { $0 as URL }
          guard let url = url else { return }
          self?.append([
            "name": url.host ?? "Shared link",
            "mimeType": "text/uri-list",
            "text": url.absoluteString,
          ])
        }
        continue
      }

      let typeIdentifier = provider.registeredTypeIdentifiers.first(where: {
        $0 != UTType.url.identifier
      }) ?? provider.registeredTypeIdentifiers.first
      guard let typeIdentifier else { continue }
      group.enter()
      provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) {
        [weak self] sourceURL, error in
        defer { group.leave() }
        guard let self = self, let sourceURL = sourceURL, error == nil else { return }
        let fileName = provider.suggestedName ?? sourceURL.lastPathComponent
        let ext = sourceURL.pathExtension.isEmpty
          ? (UTType(typeIdentifier)?.preferredFilenameExtension ?? "bin")
          : sourceURL.pathExtension
        let destination = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        do {
          let values = try sourceURL.resourceValues(forKeys: [.fileSizeKey])
          guard let size = values.fileSize, size > 0, size <= self.maxFileBytes else { return }
          try FileManager.default.copyItem(at: sourceURL, to: destination)
          var attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
          attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
          try FileManager.default.setAttributes(attributes, ofItemAtPath: destination.path)
          self.append([
            "name": fileName,
            "mimeType": UTType(typeIdentifier)?.preferredMIMEType ?? "application/octet-stream",
            "path": destination.path,
          ])
        } catch {
          try? FileManager.default.removeItem(at: destination)
        }
      }
    }

    group.notify(queue: .main) { [weak self] in
      guard let self = self else { return }
      do {
        let manifestURL = directory.appendingPathComponent("manifest.json")
        let previous = (try? Data(contentsOf: manifestURL))
          .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: String]] } ?? []
        let combined = Array((previous + self.pendingItems).suffix(8))
        let data = try JSONSerialization.data(withJSONObject: combined, options: [.sortedKeys])
        try data.write(to: manifestURL, options: .atomic)
        self.finish(with: "Shared content is ready. Open Stellar ECC to choose a conversation.")
      } catch {
        self.finish(with: "Could not save the shared content.")
      }
    }
  }

  private func append(_ item: [String: String]) {
    lock.lock()
    defer { lock.unlock() }
    guard pendingItems.count < 8 else { return }
    pendingItems.append(item)
  }

  private func finish(with message: String) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      self.statusLabel.text = message
      self.statusLabel.accessibilityLabel = message
      let button = UIButton(type: .system)
      button.setTitle("Done", for: .normal)
      button.tintColor = .white
      button.addTarget(self, action: #selector(self.done), for: .touchUpInside)
      button.translatesAutoresizingMaskIntoConstraints = false
      self.view.addSubview(button)
      NSLayoutConstraint.activate([
        button.centerXAnchor.constraint(equalTo: self.view.centerXAnchor),
        button.topAnchor.constraint(equalTo: self.statusLabel.bottomAnchor, constant: 24),
      ])
    }
  }

  @objc private func done() {
    extensionContext?.completeRequest(returningItems: nil)
  }
}
