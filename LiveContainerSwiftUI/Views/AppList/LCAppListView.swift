import SwiftUI
import UIKit

// The tab bar and the optional Apps sheet both host the same UIKit navigation stack.
struct LCAppListView: UIViewControllerRepresentable {
    @EnvironmentObject private var sharedModel: SharedModel
    @EnvironmentObject private var sceneDelegate: SceneDelegate
    @EnvironmentObject private var downloadHelper: DownloadHelper
    @AppStorage("LCIconColumns", store: LCUtils.appGroupUserDefault) private var columns = LCAppGridLayout.defaultColumns
    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) private var darkIcon = false
    @AppStorage("LCStrictHiding", store: LCUtils.appGroupUserDefault) private var strictHiding = false

    func makeUIViewController(context: Context) -> UINavigationController {
        let home = LCAppListViewController(sharedModel: sharedModel, sceneDelegate: sceneDelegate, downloadHelper: downloadHelper)
        return UINavigationController(rootViewController: home)
    }

    func updateUIViewController(_ navigation: UINavigationController, context: Context) {
        guard let home = navigation.viewControllers.first as? LCAppListViewController else { return }
        home.update(columns: columns, darkIcon: darkIcon, strictHiding: strictHiding)
    }
}

extension LCAppGridLayout {
    static let defaultColumns = SharedModel.isPhone ? 4 : 6
}

final class LCAppListViewController: UIViewController, LCAppModelDelegate, UISearchResultsUpdating {
    let sharedModel: SharedModel
    let sceneDelegate: SceneDelegate
    let downloadHelper: DownloadHelper
    private let grid = LCAppGrid()
    private let search = UISearchController(searchResultsController: nil)
    let installProgress = UIProgressView(progressViewStyle: .bar)
    var installObserver: NSKeyValueObservation?
    var installing = false {
        didSet {
            installProgress.isHidden = !installing
            if !installing {
                installObserver = nil
                installProgress.progress = 0
            }
            updateToolbar()
        }
    }
    var exportTemporaryDirectory: URL?
    weak var webController: UIViewController?

    private var columns = LCAppGridLayout.defaultColumns
    private var darkIcon = false
    private var strictHiding = false
    private var lastApps: [LCAppModel] = []
    private var lastFolders: [LCAppFolder] = []
    private var lastHiddenApps: [LCAppModel] = []
    private var unlocked = false
    private var query = ""
    var canEditLayout: Bool { sharedModel.canEditAppGrid && query.isEmpty }

    init(sharedModel: SharedModel, sceneDelegate: SceneDelegate, downloadHelper: DownloadHelper) {
        self.sharedModel = sharedModel
        self.sceneDelegate = sceneDelegate
        self.downloadHelper = downloadHelper
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let exportTemporaryDirectory {
            try? FileManager.default.removeItem(at: exportTemporaryDirectory)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "lc.appList.myApps".loc
        navigationController?.navigationBar.prefersLargeTitles = true
        navigationItem.largeTitleDisplayMode = .always
        search.searchResultsUpdater = self
        search.obscuresBackgroundDuringPresentation = false
        definesPresentationContext = true
        if #available(iOS 16.0, *) {
            navigationItem.preferredSearchBarPlacement = .stacked
        }
        navigationItem.hidesSearchBarWhenScrolling = true

        if !sharedModel.canEditAppGrid {
            NotificationCenter.default.addObserver(self, selector: #selector(refreshSharedLayout),
                                                   name: UIScene.didActivateNotification, object: nil)
        }
        grid.controller = self
        let collection = grid.collection
        // Search animates the top inset while the keyboard resizes the host.
        // Keep the grid's top edge fixed even if its height and position animate out of sync.
        collection.layer.anchorPoint = CGPoint(x: 0.5, y: 0)
        collection.frame = view.bounds
        collection.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(collection)
        setContentScrollView(collection, for: .top)
        installProgress.isHidden = !installing
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Settings may have changed an icon, lock state or the selected container.
        refresh()
    }

    @objc private func refreshSharedLayout(_ notification: Notification) {
        guard let scene = view.window?.windowScene, notification.object as? UIScene === scene else { return }
        refresh()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Attach after the initial scroll position is set so search starts collapsed.
        if navigationItem.searchController == nil {
            navigationItem.searchController = search
        }
        navigationController?.navigationBar.attachProgressView(installProgress)
        handleAppRequest()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        installProgress.removeFromSuperview()
        if isEditing { setEditing(false, animated: false) }
    }

    func update(columns: Int, darkIcon: Bool, strictHiding: Bool) {
        let changed = self.columns != columns || self.darkIcon != darkIcon
            || self.strictHiding != strictHiding || sharedModel.apps != lastApps
            || sharedModel.hiddenApps != lastHiddenApps || sharedModel.isHiddenAppUnlocked != unlocked || LCAppFolders.all != lastFolders
        self.columns = columns
        self.darkIcon = darkIcon
        self.strictHiding = strictHiding
        guard isViewLoaded else { return }
        if changed {
            let countChanged = sharedModel.apps.count != lastApps.count || sharedModel.hiddenApps.count != lastHiddenApps.count
            refresh(animateChanges: countChanged && unlocked == sharedModel.isHiddenAppUnlocked)
        }
        if sharedModel.appRequest != nil {
            DispatchQueue.main.async { [weak self] in self?.handleAppRequest() }
        }
    }

    private func refresh(animateChanges: Bool = false) {
        lastApps = sharedModel.apps
        lastHiddenApps = sharedModel.hiddenApps
        unlocked = sharedModel.isHiddenAppUnlocked
        for model in lastApps + lastHiddenApps {
            model.delegate = self
        }

        func results(_ apps: [LCAppModel], hidden: Bool) -> [LCAppModel] {
            let order = sharedModel.gridOrder(hidden: hidden)
            let ordered = order.restore(apps, id: \.gridIdentifier)
            guard !query.isEmpty else { return ordered }
            return ordered.filter {
                $0.displayName.localizedCaseInsensitiveContains(query) || $0.bundleIdentifier.localizedCaseInsensitiveContains(query)
            }
        }

        let visible = results(lastApps, hidden: false)
        let folders = LCAppFolders.all
        lastFolders = folders
        let folderIDs = Set(folders.flatMap(\.appIDs))
        let unfiled = visible.filter { !folderIDs.contains($0.gridIdentifier) }
        let folderGroups = folders.map { folder in
            (folder.name, visible.filter { folder.appIDs.contains($0.gridIdentifier) })
        }
        // Never let a search or the total count reveal a locked app.
        let showHidden = strictHiding ? unlocked : !lastHiddenApps.isEmpty
        let hidden = unlocked ? results(lastHiddenApps, hidden: true) : []
        let count = visible.count + hidden.count
        var footer: [String] = []
        if showHidden && lastHiddenApps.isEmpty {
            footer.append("lc.appList.hideAppTip".loc)
        }
        if count > 0 || !query.isEmpty {
            footer.append("lc.appList.appCounter %lld".localizeWithFormat(count))
        } else {
            footer.append((sharedModel.multiLCStatus == 2 ? "lc.appList.convertToSharedToShowInLC2" : "lc.appList.installTip").loc)
        }
        if sharedModel.multiLCStatus == 2 {
            footer.append("lc.appList.manageInPrimaryTip".loc)
        }
        grid.display(unfiled, folders: folderGroups, hidden: showHidden ? hidden : nil,
                     skeletonCount: showHidden && !unlocked ? lastHiddenApps.count : 0,
                     footer: footer.joined(separator: "\n\n"),
                     darkIcon: darkIcon, columns: columns, animateChanges: animateChanges)
        updateToolbar()
    }

    private func updateToolbar() {
        if isEditing {
            navigationItem.leftBarButtonItems = nil
            navigationItem.rightBarButtonItems = [UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
                self?.setEditing(false, animated: true)
            })]
            return
        }
        var left = [UIBarButtonItem]()
        if sharedModel.multiLCStatus != 2 {
            if installing {
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.startAnimating()
                left.append(UIBarButtonItem(customView: spinner))
            } else {
                let menu = UIMenu(children: [
                    UIAction(title: "lc.appList.installFromIpa".loc, image: UIImage(systemName: "doc.badge.plus")) { [weak self] _ in
                        self?.chooseIPA()
                    },
                    UIAction(title: "lc.appList.installFromUrl".loc, image: UIImage(systemName: "link.badge.plus")) { [weak self] _ in
                        Task { await self?.startInstallFromUrl() }
                    }
                ])
                left.append(UIBarButtonItem(systemItem: .add, menu: menu))
            }
        }
        if UserDefaults.sideStoreExist() {
            left.append(makeSideStoreItem())
        } else {
            left.append(UIBarButtonItem(image: UIImage(systemName: "questionmark"), primaryAction: UIAction(title: "lc.helpView.title".loc) { [weak self] _ in
                self?.showHelp()
            }))
        }
        navigationItem.leftBarButtonItems = left
        let link = UIBarButtonItem(image: UIImage(systemName: "link"), primaryAction: UIAction(title: "lc.appList.openLink".loc) { [weak self] _ in
            Task { await self?.promptForLink() }
        })
        link.accessibilityLabel = "lc.appList.openLink".loc
        var right = [link]
        if sharedModel.canEditAppGrid {
            right.insert(UIBarButtonItem(image: UIImage(systemName: "folder.badge.plus"), menu: folderManagementMenu()), at: 0)
            let edit = UIBarButtonItem(image: UIImage(systemName: "square.grid.2x2"), primaryAction: editLayoutAction())
            edit.accessibilityLabel = "lc.appList.editLayout".loc
            edit.isEnabled = canEditLayout && (!lastApps.isEmpty || (unlocked && !lastHiddenApps.isEmpty))
            right.insert(edit, at: 0)
        }
        navigationItem.rightBarButtonItems = right
    }

    private func makeSideStoreItem() -> UIBarButtonItem {
        let button = UIButton(type: .custom)
        button.accessibilityLabel = "SideStore"
        button.addAction(UIAction { [weak self] _ in
            LCUtils.openSideStore(delegate: self)
        }, for: .primaryActionTriggered)

        let icon = BuiltInSideStoreAppInfo.shared.iconIsDarkIcon(darkIcon)
        let imageView = UIImageView(image: icon?.withRenderingMode(.alwaysOriginal) ?? UIImage(systemName: "app"))
        let side = min(32, UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection).lineHeight.rounded())
        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        imageView.layer.cornerCurve = .continuous
        imageView.layer.cornerRadius = side * 16 / 60
        imageView.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(imageView)
        let height = button.heightAnchor.constraint(equalToConstant: 44)
        height.priority = .defaultHigh
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 44),
            height,
            imageView.centerXAnchor.constraint(equalTo: button.centerXAnchor),
            imageView.centerYAnchor.constraint(equalTo: button.centerYAnchor),
            imageView.widthAnchor.constraint(equalToConstant: side),
            imageView.heightAnchor.constraint(equalToConstant: side)
        ])
        return UIBarButtonItem(customView: button)
    }

    func saveVisibleOrder(_ identifiers: [String]) {
        sharedModel.gridOrder(hidden: false).save(identifiers)
    }

    private func folderManagementMenu() -> UIMenu {
        var actions: [UIMenuElement] = [UIAction(title: String(localized: "New Folder"), image: UIImage(systemName: "folder.badge.plus")) { [weak self] _ in
            self?.promptForFolderName()
        }]
        for folder in LCAppFolders.all {
            actions.append(UIAction(title: String(localized: "Rename \(folder.name)"), image: UIImage(systemName: "pencil")) { [weak self] _ in
                self?.promptForFolderName(folder)
            })
            actions.append(UIAction(title: String(localized: "Delete \(folder.name)"), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                var folders = LCAppFolders.all
                folders.removeAll { $0.id == folder.id }
                LCAppFolders.save(folders)
                self?.refresh()
            })
        }
        return UIMenu(title: String(localized: "Folders"), children: actions)
    }

    private func promptForFolderName(_ folder: LCAppFolder? = nil) {
        let alert = UIAlertController(title: String(localized: folder == nil ? "New Folder" : "Rename Folder"), message: nil, preferredStyle: .alert)
        alert.addTextField { field in
            field.text = folder?.name
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Save"), style: .default) { [weak self, weak alert] _ in
            guard let self, let name = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return }
            var folders = LCAppFolders.all
            if let folder, let index = folders.firstIndex(where: { $0.id == folder.id }) {
                folders[index].name = name
            } else {
                folders.append(LCAppFolder(name: name))
            }
            LCAppFolders.save(folders)
            self.refresh()
        })
        promptPresenter.present(alert, animated: true)
    }

    func assign(_ model: LCAppModel, to folder: LCAppFolder?) {
        LCAppFolders.assign(model.gridIdentifier, to: folder?.id)
        refresh()
    }

    func editLayoutAction() -> UIAction {
        UIAction(title: "lc.appList.editLayout".loc, image: UIImage(systemName: "square.grid.2x2")) { [weak self] _ in
            self?.setEditing(true, animated: true)
        }
    }

    override func setEditing(_ editing: Bool, animated: Bool) {
        guard editing != isEditing, !editing || canEditLayout else { return }
        super.setEditing(editing, animated: animated)
        if editing {
            view.endEditing(true)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
        search.searchBar.isUserInteractionEnabled = !editing
        grid.setEditingLayout(editing)
        updateToolbar()
    }

    func unlockHiddenApps() {
        guard !isEditing, !sharedModel.isHiddenAppUnlocked else { return }
        Task {
            do {
                // The shared model publishes a successful unlock to the grid.
                _ = try await LCUtils.authenticateUser()
            } catch {
                showError(error.localizedDescription)
            }
        }
    }

    func updateSearchResults(for searchController: UISearchController) {
        let text = (searchController.searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard query != text else { return }
        query = text
        refresh()
    }

    func closeNavigationView() {
        navigationController?.popToRootViewController(animated: true)
    }
}
