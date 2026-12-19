// ignore: unused_import
import 'package:intl/intl.dart' as intl;
import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for Chinese (`zh`).
class AppLocalizationsZh extends AppLocalizations {
  AppLocalizationsZh([String locale = 'zh']) : super(locale);

  @override
  String get teamKeyTitle => '团队端到端加密';

  @override
  String get teamKeyEnable => '开启团队加密';

  @override
  String get teamKeyExplain =>
      '开启后无法关闭。只加密新条目，旧条目保留原状。请先保管好个人恢复码，并尽快授权另一台管理员设备。';

  @override
  String get teamKeyReady => '本机已获授权';

  @override
  String get teamKeyLocked => '本机尚无可用的团队密钥，请联系管理员授权或刷新设备列表。';

  @override
  String get teamKeyPending => '正在更换团队密钥。请让已授权的管理员设备上线，完成后才能添加条目。';

  @override
  String get teamKeyPersonal => '请先在本机开启并解锁个人端到端加密。';

  @override
  String get teamKeyApprove => '授权此设备';

  @override
  String get teamKeyCheck => '请与成员核对设备指纹。授权后，该设备也能读取团队以往的加密条目。';

  @override
  String get teamKeyRefresh => '刷新设备列表';

  @override
  String get teamKeyRotate => '更换了团队密钥';

  @override
  String get teamKeyApproved => '授权了团队设备';

  @override
  String get teamKeyEnabled => '开启了团队加密';

  @override
  String get serverGuide =>
      '跨设备同步需要在各台设备登录同一服务器上的同一账号。仅在同一局域网传文件，可直接使用「附近设备」，由对方开启可见并确认接收。';

  @override
  String get serverChecking => '正在连接服务器…';

  @override
  String get serverReached => '已连接到服务器';

  @override
  String get serverUnreachable => '无法获取服务器配置，请检查地址和网络。';

  @override
  String get serverReset => '恢复默认服务器';

  @override
  String get serverRetry => '重新连接';

  @override
  String get clipboardTargetsHint => '同步到选中的发送设备，未选择时同步到所有设备。';

  @override
  String get transferFinishedNotice => '传输完成';

  @override
  String get scanPairCode => '扫描登录二维码';

  @override
  String get scanPairUnavailable => '无法扫码，请输入 6 位配对码。';

  @override
  String get anonymousCrashes => '发送匿名崩溃报告';

  @override
  String get manualDownload => '前往官网下载';

  @override
  String get reconnectGoogleDrive => '重新授权 Google Drive';

  @override
  String get useOriginalDriveAccount => '请选择原来的 Google 账号。授权成功后会保留原有文件和网盘设置。';

  @override
  String get aiDelivery => 'AI 文件投递';

  @override
  String get aiDeliveryHint =>
      '自动为本机 AI 工具安装 Skill，并在 Claude Desktop、Cursor 里添加 MCP 服务。保持桌面端运行，即可让 AI 把指定文件发到当前账号的抽屉。';

  @override
  String get aiDeliveryReady => '已启用。新开一个 AI 会话，试试「把报告发到我的抽屉」。';

  @override
  String get aiDeliveryGuide => 'Skill 安装教程';

  @override
  String get aiDeliveryWorking => '正在更新投递设置…';

  @override
  String get aiDeliveryFailed => '无法更新 AI 文件投递。请检查技能目录的写入权限及同名文件后重试。';

  @override
  String get p2pRelaySetting => 'P2P 中继';

  @override
  String get p2pRelayAutomatic => '自动';

  @override
  String get p2pRelayRestartHint =>
      '支持账号同步的服务器会将中继设置用于同账号设备。留空使用自动中继，重新登录或重启后生效。';

  @override
  String get p2pRelayInvalidUrl => '请输入有效的 HTTPS 中继地址。';

  @override
  String get serverAnnouncement => '服务器公告';

  @override
  String get dismissAnnouncement => '关闭公告';

  @override
  String get sessionOnlyUntilQuit => '系统密钥库不可用，本次登录仅在退出应用前有效。';

  @override
  String get sessionStoreLocked => '无法读取系统密钥库。请解锁密钥库或重新登录。';

  @override
  String get cloudChecksumMismatch => '下载文件校验失败';

  @override
  String get copyDeviceCode => '复制确认码';

  @override
  String get copyDeviceCodeFailed => '复制失败，请选中数字手动复制';

  @override
  String get deviceCodePrompt => '在浏览器中输入以下确认码，授权这台设备。';

  @override
  String get showLoginWindow => '打开登录窗口';

  @override
  String oauthDeviceCode(String code) {
    return '请在浏览器中输入 $code，授权这台设备。';
  }

  @override
  String get httpLoginWarning => 'HTTP 会明文发送密码和登录令牌。在不可信网络上请使用 HTTPS。';

  @override
  String get cancel => '取消';

  @override
  String get waitingForStorageConfirmation => '等待存储确认…';

  @override
  String get sendingFile => '正在发送文件';

  @override
  String get transferCanceled => '传输已取消';

  @override
  String get googleSignInRequiresAnHttps => 'Google 登录需要 HTTPS 服务器地址。';

  @override
  String get googleSignInIsNotEnabled => '此服务器尚未启用 Google 登录。';

  @override
  String get theServerReturnedAnInvalidGoogle => '服务器返回了无效的 Google 授权地址。';

  @override
  String get back => '返回';

  @override
  String get closeMenu => '关闭菜单';

  @override
  String get remove => '移出';

  @override
  String get settings => '设置';

  @override
  String downloadingUpdateProgress(Object version, Object value) {
    return '正在下载 $version · $value%';
  }

  @override
  String installingDropdrawerWillRestartAutomatically(Object version) {
    return '正在安装 $version，DropDrawer 将自动重启';
  }

  @override
  String get openingTheSystemInstaller => '正在打开系统安装界面';

  @override
  String get updateFailed => '更新失败';

  @override
  String versionIsAvailable(Object version) {
    return '新版本 $version 可用';
  }

  @override
  String get openInstaller => '打开安装包';

  @override
  String get retry => '重试';

  @override
  String get update => '更新';

  @override
  String get later => '稍后';

  @override
  String get couldnTCheckForUpdatesTry => '检查更新失败，请稍后重试。';

  @override
  String get couldnTSaveTheInstallerCheck => '无法保存安装包，请检查磁盘空间后重试。';

  @override
  String get couldnTStartTheInstallerTry => '无法启动安装程序，请稍后重试。';

  @override
  String get confirmTheUpdateInTheSystem => '请在系统安装界面中确认更新。';

  @override
  String get theUpdateDidnTFinishYou => '更新没有完成，可以再试一次。';

  @override
  String get ifTheInstallationDidnTFinish => '如果没有完成安装，可以再点一次「更新」。';

  @override
  String get allowDropdrawerToInstallAppsThen =>
      '请允许 DropDrawer 安装应用，返回后再点一次「更新」。';

  @override
  String get theNewVersionIsSignedDifferently =>
      '新版本的签名与当前应用不同，无法自动替换。可以打开安装包手动安装。';

  @override
  String get theNewVersionUsesTheRelease =>
      '新版本使用了正式签名，与当前安装的测试版不同。请先卸载 DropDrawer 再安装新版本；抽屉内容保存在服务端，不会丢失。';

  @override
  String get dropdrawerDoesnTHavePermissionTo =>
      '没有权限替换当前的 DropDrawer，可以打开安装包手动安装。';

  @override
  String get thisInstallerSBuildNumberIsn => '这个安装包的构建号不比当前版本新，请从发布页选择对应的安装包。';

  @override
  String get couldnTOpenTheInstallerDownload => '无法打开安装包，请从发布页下载。';

  @override
  String get canTReachGithubCheckYour => '连不上 GitHub，请检查网络后重试。';

  @override
  String get githubIsTemporarilyLimitingUpdateChecks =>
      '官网版本列表暂不可用，备用的 GitHub 检查已限流，请稍后再试。';

  @override
  String githubRateLimitedUntil(Object value) {
    return '官网版本列表暂不可用，备用的 GitHub 检查已限流，请在 $value 之后再试。';
  }

  @override
  String get githubCanTProvideVersionInformation => 'GitHub 暂时无法提供版本信息，请稍后重试。';

  @override
  String get theDownloadedInstallerIsIncompleteOr => '下载的安装包不完整或已损坏，请重新下载。';

  @override
  String get checkAutomatically => '自动检查';

  @override
  String get checkForUpdates => '检查更新';

  @override
  String get releases => '发布页';

  @override
  String get releaseNotes => '更新说明';

  @override
  String get aboutUpdates => '关于与更新';

  @override
  String get checkForUpdatesAutomatically => '自动检查更新';

  @override
  String get changeStorageLocationHint => '更换存储位置请使用「添加云盘」。';

  @override
  String get keepCurrentValue => '留空保留原值';

  @override
  String get updateAndRestart => '更新并重启';

  @override
  String availableUpdateSize(Object version, Object mb) {
    return '新版本 $version · $mb MB';
  }

  @override
  String updateToMb(Object version, Object mb) {
    return '更新到 $version（$mb MB）';
  }

  @override
  String get readingVersion => '正在读取版本…';

  @override
  String get getNewVersionsForThisPlatform => '这个平台的新版本请从发布页获取。';

  @override
  String get developmentBuildNoReleaseTagAt => '开发版本不检查更新。';

  @override
  String get checksForANewVersionOnce => '每天自动检查一次新版本。';

  @override
  String get automaticChecksAreOff => '已关闭自动检查。';

  @override
  String get checkingForUpdates => '正在检查更新…';

  @override
  String get aNewVersionWasReleasedBut => '已有新版本发布，但还没有这个平台的安装包。';

  @override
  String get youReUpToDate => '已是最新版本。';

  @override
  String versionIsReadyToInstall(Object version) {
    return '新版本 $version 可以更新。';
  }

  @override
  String downloadingAndVerifyingProgress(Object value) {
    return '正在下载并校验 $value%…';
  }

  @override
  String get installingDropdrawerWillRestartAutomatically2 =>
      '正在安装，DropDrawer 将自动重启。';

  @override
  String get openingTheSystemInstaller2 => '正在打开系统安装界面…';

  @override
  String get updateFailedTryAgain => '更新失败，请重试。';

  @override
  String get enterAValidEmailAddressFirst => '请先填写有效的邮箱地址';

  @override
  String get verificationCodeSentCheckYourEmail => '验证码已发送，请查收邮件（10 分钟内有效）';

  @override
  String get passwordResetSignInWithYour => '密码已重置，请使用新密码登录';

  @override
  String get thisServerRequiresAnInvitationCode =>
      '当前服务器需要邀请码，请先填写邀请码再使用 Google 注册';

  @override
  String get enterAValidServerAddressFirst => '请先填写有效的服务器地址。';

  @override
  String get continueLabel => '继续';

  @override
  String get createAccountAndConnect => '创建账号并连接';

  @override
  String get resetPassword => '确认重置密码';

  @override
  String get resetYourPasswordWithAnEmail => '通过邮箱验证码重置密码';

  @override
  String get aDrawerForFilesAcrossYour => '跨端文件暂存抽屉';

  @override
  String get server => '服务器';

  @override
  String get account => '账号';

  @override
  String get usernameOrVerifiedEmail => '用户名或已验证邮箱';

  @override
  String get enterYourUsername => '输入用户名';

  @override
  String get email => '邮箱';

  @override
  String get verificationCode => '验证码';

  @override
  String get n6Digits => '6 位数字';

  @override
  String get sending => '发送中…';

  @override
  String get sendCode => '获取验证码';

  @override
  String get invitationCode => '邀请码';

  @override
  String get enterTheInvitationCodeFromYour => '输入管理员发放的邀请码';

  @override
  String get newPassword => '新密码';

  @override
  String get password => '密码';

  @override
  String get atLeast6Characters => '至少 6 位';

  @override
  String get finishGoogleAuthorizationInYourBrowser =>
      '请在系统浏览器完成 Google 授权，然后返回 DropDrawer。';

  @override
  String get stopWaiting => '取消等待';

  @override
  String get signUpWithGoogle => '使用 Google 注册';

  @override
  String get signInWithGoogle => '使用 Google 登录';

  @override
  String get forgotPassword => '忘记密码？';

  @override
  String get privacy => '隐私说明';

  @override
  String get noAccountCreateOne => '还没有账号？创建一个';

  @override
  String get haveAnAccountSignIn => '已有账号，返回登录';

  @override
  String fromDevice(Object cleanDeviceName) {
    return '来自 $cleanDeviceName';
  }

  @override
  String get sourceOffline => '来源离线';

  @override
  String get p2pCloud => 'P2P · 云端';

  @override
  String get p2pDirect => 'P2P 直连';

  @override
  String get savedToCloud => '已存云盘';

  @override
  String get createShareLink => '创建外链分享';

  @override
  String get copyText => '复制文本';

  @override
  String get copiedToClipboard => '已复制到剪贴板';

  @override
  String get saveToCloudAvailableOffline => '转存到云盘 (离线可下)';

  @override
  String get copyFilePasteIntoFileExplorer => '复制文件 (可直接 Ctrl+V 粘贴到资源管理器)';

  @override
  String get copyFilePasteIntoFileManager => '复制文件 (可直接 Ctrl+V 粘贴到文件管理器)';

  @override
  String get copyFilePasteIntoFinderOr => '复制文件 (可直接 ⌘V 粘贴到微信/访达)';

  @override
  String fileCopiedPasteItWith(Object pasteShortcutLabel) {
    return '已复制文件，可直接 $pasteShortcutLabel 粘贴';
  }

  @override
  String get couldnTCopyTheFile => '复制文件失败';

  @override
  String get showInFileExplorerOrDrag => '在资源管理器中显示 (也可直接按住卡片拖出)';

  @override
  String get showInFileManagerOrDrag => '在文件管理器中显示 (也可直接按住卡片拖出)';

  @override
  String get showInFinderOrDragThe => '在访达中显示 (也可直接按住卡片拖出)';

  @override
  String get shareOpenInAnotherApp => '系统分享 / 其他应用打开';

  @override
  String get couldnTOpenTheShareSheet => '打开系统分享失败';

  @override
  String get downloadP2pFirst => 'P2P 优先下载';

  @override
  String get downloadFromCloud => '从云端下载';

  @override
  String get removeFromDrawer => '移出抽屉';

  @override
  String removeFailedError(Object e) {
    return '移出失败：$e';
  }

  @override
  String get preparingDownload => '正在准备下载';

  @override
  String get connectingOverP2p => '正在建立 P2P 连接';

  @override
  String get p2pLanCopy => 'P2P 局域网副本';

  @override
  String get p2pDirectConnection => 'P2P 端到端直连';

  @override
  String get p2pEncryptedRelay => 'P2P 加密中继';

  @override
  String get cloudDownload => '云端高速下载';

  @override
  String get canceling => '正在取消';

  @override
  String get cancelUpload => '取消上传';

  @override
  String get cancelDownload => '取消下载';

  @override
  String sendingToProgress(Object value, Object value2) {
    return '正在发送给 $value · $value2%';
  }

  @override
  String get cancelSending => '取消发送';

  @override
  String transferFailedError(Object error) {
    return '传输失败：$error';
  }

  @override
  String fromDeviceName(Object device) {
    return '来自 $device';
  }

  @override
  String get yourSessionHasExpiredAnAdministrator =>
      '登录状态已失效（可能被管理员强制下线或账号已停用），请重新登录';

  @override
  String get defaultCloudStorage => '默认云盘';

  @override
  String get thisVersionIsTooOldUpdate => '当前版本过低，请更新 DropDrawer 后再使用';

  @override
  String get yourSessionHasExpiredSignIn => '登录状态已失效，请重新登录';

  @override
  String get canTReachTheServerRight => '暂时无法连接服务器，请下拉刷新重试';

  @override
  String get couldnTOpenTheBrowser => '无法打开系统浏览器。';

  @override
  String get googleSignInTimedOutTry => 'Google 登录已超时，请重试。';

  @override
  String get sharedContentReceivedItWillSync => '已接收外部分享内容，登录后将自动同步到抽屉';

  @override
  String get sent => '发送已完成';

  @override
  String get sendingCanceled => '已取消发送';

  @override
  String p2pSendFailed(Object err) {
    return 'P2P 发送失败：$err';
  }

  @override
  String get downloadCanceled => '已取消下载';

  @override
  String get lanCopy => '局域网副本';

  @override
  String packingFolder(Object folderName) {
    return '正在打包文件夹「$folderName」...';
  }

  @override
  String packingFolderFailed(Object folderName, Object e) {
    return '打包文件夹「$folderName」失败: $e';
  }

  @override
  String get cloudUploadsAreTurnedOffOn => '服务器已关闭云端上传，文件将只通过设备间 P2P 传输';

  @override
  String p2pRegisterNotice(Object e) {
    return 'P2P 注册提示: $e';
  }

  @override
  String addedP2pOnly(Object name) {
    return '已加入「$name」(纯 P2P 端到端直连)';
  }

  @override
  String addItemFailed(Object name, Object e) {
    return '添加「$name」失败: $e';
  }

  @override
  String get textSyncedToAllDevices => '文本已同步到所有设备';

  @override
  String get cancelingSend => '正在取消发送';

  @override
  String cancelSendFailed(Object e) {
    return '取消发送失败：$e';
  }

  @override
  String get file => '文件';

  @override
  String uploadingFilesToCloud(int count) {
    return '正在上传 $count 个文件到云盘';
  }

  @override
  String get uploadingToTheCloud => '正在上传到云盘';

  @override
  String transferringFiles(int count) {
    return '正在传输 $count 个文件';
  }

  @override
  String get transferringFile => '正在传输文件';

  @override
  String itemAwaitingCloudConfirmation(Object itemName) {
    return '$itemName · 等待云盘确认…';
  }

  @override
  String get cloudUploadsAreTurnedOffOn2 => '服务器已关闭云端上传，请使用设备间 P2P 传输';

  @override
  String savedToBackend(Object defaultStorageBackendName) {
    return '已转存到「$defaultStorageBackendName」';
  }

  @override
  String get uploadCanceled => '已取消上传';

  @override
  String cloudUploadFailed(Object e) {
    return '上传云端失败: $e';
  }

  @override
  String get cancelingDownload => '正在取消下载';

  @override
  String cancelDownloadFailed(Object e) {
    return '取消下载失败：$e';
  }

  @override
  String get p2pLocalNotReady => '本机 P2P 节点未能启动，可再次点下载重试。';

  @override
  String get waitingForDownloadSource => '等待可用下载来源';

  @override
  String get noDownloadSource => '暂时没有可用的 P2P 来源或已完成的云端副本。';

  @override
  String get theSourceDeviceIsOfflineAnd => '来源设备离线，文件尚未存到云端';

  @override
  String downloadFailedError(Object e) {
    return '下载失败：$e';
  }

  @override
  String downloadedFromBackend(Object backendName) {
    return '已从「$backendName」下载完成';
  }

  @override
  String cloudDownloadFailed(Object e) {
    return '云端下载失败: $e';
  }

  @override
  String get nothingToDownloadTextItemsAnd => '没有需要下载的文件';

  @override
  String downloadingFilesBatch(int filesLength) {
    return '正在批量下载 $filesLength 个文件...';
  }

  @override
  String downloadsStartedTo(int okCount, Object dir) {
    return '已发起/完成 $okCount 个文件下载 → $dir';
  }

  @override
  String get theSelectedItemsAreAlreadyIn => '所选条目均已存云盘或不在本机';

  @override
  String uploadingFilesBatchTo(
    int eligibleLength,
    Object defaultStorageBackendName,
  ) {
    return '正在批量上传 $eligibleLength 个文件到「$defaultStorageBackendName」...';
  }

  @override
  String savedFilesToCloud(int eligibleLength) {
    return '已完成 $eligibleLength 个文件的云端转存';
  }

  @override
  String clearedWithFailures(Object deleted, Object failed) {
    return '已清理 $deleted 项，$failed 项资源删除失败，条目已保留，可重试。';
  }

  @override
  String drawerCleared(int deleted) {
    return '已清空抽屉（共清理 $deleted 项）';
  }

  @override
  String removedItems(int deleted) {
    return '已移出 $deleted 个条目';
  }

  @override
  String get couldnTConfirmTheCleanupTry => '清理结果未确认，请稍后重试。';

  @override
  String get newFilesP2pOnlyNothingIs => '新文件策略：纯 P2P 直连（不上传服务器/云盘）';

  @override
  String policyAlwaysUpload(Object defaultStorageBackendName) {
    return '新文件策略：强制上传至「$defaultStorageBackendName」';
  }

  @override
  String policySmart(Object mb) {
    return '新文件策略：智能分流（<${mb}MB 自动云存，大文件纯 P2P）';
  }

  @override
  String get downloadFolderResetToTheDefault => '已恢复默认下载目录';

  @override
  String downloadFolderChanged(Object customDownloadDir) {
    return '下载目录已改为 $customDownloadDir';
  }

  @override
  String get notConnectedToTheServer => '未连接到服务器';

  @override
  String get shareLinksAreTurnedOffOn => '服务器已关闭外链分享';

  @override
  String get selectAtLeastOneItem => '请至少选择一个条目';

  @override
  String fileOnlyOnSourceDevice(Object itemName) {
    return '文件「$itemName」仅存在于来源设备且尚未上云，请在原设备先点“存云盘”后再分享';
  }

  @override
  String savingBeforeSharing(Object itemName) {
    return '外链分享前正在自动转存「$itemName」到云端...';
  }

  @override
  String autoUploadFailed(Object itemName, Object error) {
    return '「$itemName」自动上传失败：$error';
  }

  @override
  String shareLinkCreated(Object value) {
    return '已生成外链分享：$value';
  }

  @override
  String get shareLinkRevoked => '已撤销外链分享';

  @override
  String get notConnectedToServer => '未连接服务器';

  @override
  String get textPreview => '文本预览';

  @override
  String get imagePreview => '图片预览';

  @override
  String get fileDetails => '文件详情';

  @override
  String get backToDrawer => '返回抽屉';

  @override
  String get fileName => '文件名';

  @override
  String get size => '大小';

  @override
  String get sourceDevice => '来源设备';

  @override
  String get added => '添加时间';

  @override
  String get transferMethod => '传输方式';

  @override
  String get cloudCache => '云端缓存';

  @override
  String get p2pDirectOnly => '仅 P2P 直连';

  @override
  String get expires => '到期清理';

  @override
  String get neverExpires => '永不过期';

  @override
  String get localCopy => '本地缓存';

  @override
  String get savedOnThisDevice => '已保存到本机';

  @override
  String get locationOnThisDevice => '本机位置';

  @override
  String get info => '信息';

  @override
  String get transfer => '传输';

  @override
  String get cloudDownloadShort => '云端下载';

  @override
  String sendingToDevice(Object value) {
    return '正在发送给 $value';
  }

  @override
  String get downloadItToViewTheOriginal => '下载到本机后可查看原图';

  @override
  String get downloadItToViewTheFull => '下载到本地后可查看高清原图';

  @override
  String get transferStatus => '传输状态';

  @override
  String get p2pEndToEndOnly => '仅 P2P 端到端直连';

  @override
  String get localPath => '本机路径';

  @override
  String get copyAllText => '复制全部文本';

  @override
  String get copiedAllText => '已复制全部文本';

  @override
  String get quickLook => '快速查看';

  @override
  String get open => '打开';

  @override
  String get noAppCanOpenThisFile => '没有可以打开这个文件的应用';

  @override
  String get share => '分享…';

  @override
  String get saveToPhotos => '存到相册';

  @override
  String get savedToPhotos => '已保存到系统相册';

  @override
  String get couldnTSaveToPhotosCheck => '保存相册失败（请检查相册权限）';

  @override
  String get saveToCloudDownloadableWhileThe => '存到云盘（来源离线也能下载）';

  @override
  String get link => '外链';

  @override
  String get copyFile => '复制文件';

  @override
  String get showInFileExplorer => '在资源管理器中显示';

  @override
  String get showInFileManager => '在文件管理器中显示';

  @override
  String get showInFinder => '访达中显示';

  @override
  String get share2 => '系统分享';

  @override
  String get saveToCloudShort => '存云盘';

  @override
  String get shareLink => '外链分享';

  @override
  String get pressACombinationThatIncludesCtrl =>
      '请按下含 Ctrl、Alt 或 Win 的组合键，也可使用 F1–F24。按 Esc 取消。';

  @override
  String get pressAKeyCombinationItMust =>
      '请直接按下组合键（需含 ⌘ / ⌥ / ⌃ 或 F1-F12，Esc 取消）';

  @override
  String hotkeyActive(Object label) {
    return '已生效：$label';
  }

  @override
  String hotkeyTakenChooseAnother(Object label) {
    return '系统可能已占用 $label，请换一个组合键';
  }

  @override
  String hotkeyUpdatedTo(Object label) {
    return '全局呼出快捷键已更新为 $label';
  }

  @override
  String hotkeyTakenTryAnother(Object label) {
    return '系统可能已占用 $label，请尝试其他组合';
  }

  @override
  String hotkeySetTo(Object label) {
    return '全局呼出快捷键已设为 $label';
  }

  @override
  String get smart => '智能';

  @override
  String get p2pOnly => '纯 P2P';

  @override
  String get serverDefault => '跟随服务器';

  @override
  String get n24Hours => '24 小时';

  @override
  String get n7Days => '7 天';

  @override
  String get n30Days => '30 天';

  @override
  String daysCount(int value) {
    return '$value 天';
  }

  @override
  String hoursCount(int cap) {
    return '$cap 小时';
  }

  @override
  String get preferences => '偏好设置';

  @override
  String get smartSendsSmallFilesToThe =>
      '智能模式下小文件同步存云盘、大文件直连 P2P；纯 P2P 不经服务器；存云盘支持离线下载。';

  @override
  String get transferPolicyForNewFiles => '新文件传输策略';

  @override
  String get transferPolicy => '传输策略';

  @override
  String get smartModeCloudThreshold => '智能模式上云阈值';

  @override
  String get cloudThreshold => '上云阈值';

  @override
  String get inSmartModeFilesSmallerThan =>
      '智能模式下，小于该体积的文件同时缓存到云盘，更大的只走 P2P 直连。';

  @override
  String get autoCleanup => '自动清理';

  @override
  String get expiredItemsAreRemovedFromThe => '到期后自动清理云端缓存与列表记录。';

  @override
  String get defaultExpiration => '默认过期时间';

  @override
  String get expiration => '过期时间';

  @override
  String get downloads => '下载';

  @override
  String get saveLocation => '保存位置';

  @override
  String get filesDropdrawer => '「文件」App › DropDrawer';

  @override
  String get loading => '加载中…';

  @override
  String get restoreDefaultLocation => '恢复默认位置';

  @override
  String get transfersAutoCleanup => '传输与自动清理';

  @override
  String get smartSmallFilesAlsoGoTo =>
      '智能：小文件同时存云盘、大文件只走 P2P；纯 P2P：不经过服务器；强制存云盘：来源离线也能下载';

  @override
  String get defaultExpirationCleanup => '默认过期自动清理';

  @override
  String get newFilesAndTextAreRemoved => '新拖入的文件/文本到期后自动清理云端缓存与抽屉记录';

  @override
  String get smartModeAutoUploadThreshold => '智能模式自动上云阈值';

  @override
  String get filesSmallerThanThisAreCached => '小于该体积自动缓存至云盘，超过则纯 P2P 端到端直连';

  @override
  String get defaultDownloadFolder => '默认下载目录';

  @override
  String get restoreDefault => '恢复默认';

  @override
  String get loadingDots => '加载中...';

  @override
  String get changeFolder => '更改目录';

  @override
  String get windowWindowsIntegration => '窗口与 Windows 集成';

  @override
  String get windowMacosIntegration => '窗口与 macOS 集成';

  @override
  String get windowLinuxIntegration => '桌面集成';

  @override
  String get drawerEdge => '边缘抽屉停靠侧';

  @override
  String get youCanAlsoDragTheEdge => '也可直接按住边缘悬浮手柄上下或跨屏拖动调整';

  @override
  String get leftSideOfTheScreen => '屏幕左侧';

  @override
  String get rightSideOfTheScreen => '屏幕右侧';

  @override
  String get globalShortcutToOpenTheDrawer => '全局快捷键呼出抽屉';

  @override
  String get opensOrClosesTheDrawerFrom => '任意应用下快速展开或收起抽屉，可自定义避免冲突';

  @override
  String get currentShortcut => '当前快捷键';

  @override
  String get pressAKeyCombination => '按下组合键...';

  @override
  String get clickToChange => '点击修改';

  @override
  String hotkeyReady(Object hotkeyLabel) {
    return '全局监听已就绪 · 任意应用按 $hotkeyLabel 即可呼出';
  }

  @override
  String get theGlobalShortcutMayAlreadyBe => '全局快捷键可能已被占用，请换一个组合键';

  @override
  String get linuxShortcutGuide =>
      '在偏好设置的「桌面集成」中开启全局快捷键。Wayland 可能会请你确认按键组合，未授权时仅在窗口内生效。';

  @override
  String get waylandBlocksGlobalShortcuts =>
      '请在系统弹窗中允许快捷键。若桌面环境不支持或未授权，快捷键仅在窗口获得焦点时生效。';

  @override
  String get dropdrawerNeedsMacosAccessibilityPermissionTo =>
      '需要开启 macOS「辅助功能」权限才能在其他应用下响应全局快捷键';

  @override
  String get openAccessibilitySettings => '前往开启辅助功能';

  @override
  String get permissionGrantedTheGlobalShortcutWorks => '已检测到权限，全局快捷键立即生效';

  @override
  String get permissionNotDetectedYetEnableDropdrawer =>
      '尚未检测到权限，请在系统设置中勾选 dropdrawer_app';

  @override
  String get checkAgain => '重新检测';

  @override
  String get showTheDrawerInTheTaskbar => '在任务栏显示抽屉';

  @override
  String get showTaskbarInEdgeMode => '边缘抽屉也显示任务栏图标';

  @override
  String get taskbarInEdgeModeHint => '登录和常规窗口始终显示图标，关闭窗口时最小化。切回边缘抽屉后按此设置显示。';

  @override
  String get showDockInEdgeMode => '边缘抽屉也显示 Dock 图标';

  @override
  String get whenOffOpenTheDrawerFrom => '关闭时可通过系统托盘打开抽屉';

  @override
  String get dockInEdgeModeHint => '登录和常规窗口始终显示图标。关闭后，切回边缘抽屉时隐藏图标。';

  @override
  String get translucentBackground => '毛玻璃背景';

  @override
  String get notSupportedOnThisSystemRequires =>
      '当前系统不支持（需 Windows 11 22H2 及以上），已使用不透明背景';

  @override
  String get usesTheWindows11MicaAcrylic =>
      '使用 Windows 11 的 Mica / 亚克力效果；如背景显示异常可关闭';

  @override
  String get launchAtLogin => '开机自动启动';

  @override
  String get staysInTheSystemTrayWhen => '登录 Windows 时自动驻留系统托盘';

  @override
  String get runsQuietlyInTheMenuBar => '登录 macOS 时自动静默驻留状态栏与屏幕边缘';

  @override
  String get startsWhenYouLogInToLinux => '登录桌面时自动启动 DropDrawer';

  @override
  String get launchAtLoginTurnedOn => '已开启开机自启动';

  @override
  String get launchAtLoginTurnedOff => '已关闭开机自启动';

  @override
  String get couldnTChangeLaunchAtLogin => '修改开机自启动失败';

  @override
  String shareClipboardText(Object url, Object plainPasscode) {
    return '链接：$url\n提取码：$plainPasscode';
  }

  @override
  String get thisServerRequiresAPasscodeFor => '服务器要求外链必须设置提取码';

  @override
  String get shareLinkCreatedAndCopiedTo => '外链已生成并自动复制到剪贴板';

  @override
  String get manageShareLinks => '外链管理';

  @override
  String createBundleLinkItems(int targetItemsLength) {
    return '打包创建外链 ($targetItemsLength 项)';
  }

  @override
  String bundleLinkCount(Object targetItemsLength) {
    return '打包外链 ($targetItemsLength)';
  }

  @override
  String get createShareLink2 => '创建外链';

  @override
  String get shareLinksTitle => '外链管理';

  @override
  String get refreshShareLinks => '刷新外链列表';

  @override
  String get shareLinksAreTurnedOffOn2 => '服务器已关闭外链分享，暂时无法创建新的外链。';

  @override
  String createdLinksCount(Object shareLinksLength) {
    return '已创建的外链 ($shareLinksLength)';
  }

  @override
  String get noShareLinksYetNclickAn => '暂无外链分享\n点击单条链接图标，或进入「多选」打包创建合集外链';

  @override
  String get n1Hour => '1 小时';

  @override
  String get forever => '永久';

  @override
  String get unlimited => '不限';

  @override
  String get n1TimeBurnAfterReading => '1 次（阅后即焚）';

  @override
  String get n5Times => '5 次';

  @override
  String get n20Times => '20 次';

  @override
  String hoursCountH(int h) {
    return '$h 小时';
  }

  @override
  String valueAtCap(Object value) {
    return '$value（上限）';
  }

  @override
  String timesAtCap(int n) {
    return '$n 次（上限）';
  }

  @override
  String bundleItemsSize(int itemsLength, Object value) {
    return '打包 $itemsLength 项 · $value';
  }

  @override
  String get sharedContent => '分享内容';

  @override
  String get browserShareNeedsSender =>
      '没有云端副本的文件需要局域网直传。请保持发送端 DropDrawer 在线。';

  @override
  String uploadBeforeShareNote(
    int pendingUploadCount,
    Object defaultStorageBackendName,
  ) {
    return '生成前会先把 $pendingUploadCount 个文件上传到「$defaultStorageBackendName」，拿到链接的人用浏览器即可下载，无需登录。';
  }

  @override
  String get anyoneWithTheLinkCanDownload => '拿到链接的人用浏览器即可下载，无需登录。';

  @override
  String andMoreItems(int value) {
    return '以及另外 $value 项';
  }

  @override
  String get bundleTitle => '合集标题';

  @override
  String firstNameAndMore(Object firstName, int itemsLength) {
    return '$firstName 等 $itemsLength 项';
  }

  @override
  String get access => '访问设置';

  @override
  String get thisServerRequiresAPasscodeFor2 => '服务器要求外链必须设置提取码。';

  @override
  String get ifYouLeaveThePasscodeEmpty => '提取码留空时，任何拿到链接的人都能下载。';

  @override
  String get expiresAfter => '有效期';

  @override
  String get downloads2 => '下载次数';

  @override
  String get passcodeRequired => '提取码（必填）';

  @override
  String get passcode => '提取码';

  @override
  String get leaveEmptyForPublic => '留空为公开';

  @override
  String get generateA4CharacterPasscode => '随机生成 4 位提取码';

  @override
  String get creating => '正在生成…';

  @override
  String get uploadAndCreateLink => '上传并生成外链';

  @override
  String get createBundleLinkAndCopy => '生成合集外链并复制';

  @override
  String get createLinkAndCopy => '生成外链并复制';

  @override
  String get createdAndCopiedToTheClipboard => '已生成并复制到剪贴板';

  @override
  String get linkLabel => '链接';

  @override
  String get copyAgain => '再次复制';

  @override
  String get copiedLinkDetails => '已复制外链信息';

  @override
  String get openInBrowser => '在浏览器中打开';

  @override
  String createdLinksCountFull(Object shareLinksLength) {
    return '已创建的外链（$shareLinksLength）';
  }

  @override
  String get longPressOrOpenAnyItem => '在首页长按或打开任意一项即可创建外链；多选后可打包成合集。';

  @override
  String get tapALinkToCopyOpen => '点按一条外链可以复制、打开或撤销。';

  @override
  String get loadingEllipsis => '正在加载…';

  @override
  String get noShareLinksYet => '还没有外链';

  @override
  String bundleOfItems(int itemCount) {
    return '$itemCount 项合集';
  }

  @override
  String get passcodeRequired2 => '需提取码';

  @override
  String downloadedOfMax(Object downloadCount, Object maxDownloads) {
    return '已下载 $downloadCount/$maxDownloads 次';
  }

  @override
  String downloadedCount(int downloadCount) {
    return '已下载 $downloadCount 次';
  }

  @override
  String get expired => '已过期';

  @override
  String get downloadLimitReached => '次数用尽';

  @override
  String get neverExpires2 => '永久有效';

  @override
  String get copyLink => '复制链接';

  @override
  String get linkCopied => '已复制外链';

  @override
  String get revokeLink => '撤销外链';

  @override
  String primaryNameAndMore(Object primaryName, int itemsLength) {
    return '$primaryName 等 $itemsLength 项';
  }

  @override
  String sizeUploadBeforeShare(
    Object value,
    int pendingUploadCount,
    Object defaultStorageBackendName,
  ) {
    return '$value · 生成前自动上云 $pendingUploadCount 个文件至「$defaultStorageBackendName」';
  }

  @override
  String sizeReadyNoSignIn(Object value) {
    return '$value · 已就绪，外部浏览器免登录提取';
  }

  @override
  String optionalDefaultTitle(Object primaryName, Object itemsLength) {
    return '可选，默认「$primaryName 等 $itemsLength 项」';
  }

  @override
  String get downloadLimit => '下载次数限制';

  @override
  String get oneTimeBurn => '1次(阅后即焚)';

  @override
  String get leaveEmptyForPublicAccess => '留空为公开免密';

  @override
  String get uploadToCloudAndCreateLink => '自动上云并生成外链';

  @override
  String get copyLinkAgain => '再次复制链接';

  @override
  String get previewInBrowser => '在浏览器中打开预览';

  @override
  String copyLinkUrl(Object fullUrl) {
    return '复制外链 ($fullUrl)';
  }

  @override
  String linkCopiedUrl(Object fullUrl) {
    return '已复制外链：$fullUrl';
  }

  @override
  String get openInBrowserShort => '浏览器打开';

  @override
  String daysLeft(int diffInDays) {
    return '剩余 $diffInDays 天';
  }

  @override
  String hoursLeft(int diffInHours) {
    return '剩余 $diffInHours 小时';
  }

  @override
  String minutesLeft(int value) {
    return '剩余 $value 分钟';
  }

  @override
  String get quarkDrive => '夸克网盘';

  @override
  String get baiduNetdisk => '百度网盘';

  @override
  String get webdavStorage => 'WebDAV 网盘';

  @override
  String get serverLocalStorage => '服务器本地盘';

  @override
  String get enterTheGoogleOauthClientId =>
      '请先填写 Google OAuth Client ID 和 Client Secret';

  @override
  String get googleDriveAuthorizationOpenedInYour =>
      '已打开浏览器授权 Google Drive，同意后点下方「刷新列表」即可';

  @override
  String authorizationFailedToStart(Object e) {
    return '发起授权失败: $e';
  }

  @override
  String get enterARefreshTokenOrUse =>
      '请填写 Refresh Token，或点击上方「浏览器一键授权 Google」';

  @override
  String get pasteTheCookieFromPanQuark => '请粘贴 pan.quark.cn 的 Cookie';

  @override
  String get storageSaved => '已保存云盘配置';

  @override
  String saveFailedColon(Object e) {
    return '保存失败: $e';
  }

  @override
  String get cloudStorage => '云盘与存储';

  @override
  String get refreshStorageList => '刷新存储列表';

  @override
  String get cloudStorage2 => '云盘与存储';

  @override
  String get editStorage => '编辑存储';

  @override
  String get configured => '已配置';

  @override
  String get addStorage => '添加云盘';

  @override
  String get theServerAdministratorHasDisabledEvery =>
      '服务器管理员已停用所有可添加的存储类型，暂时无法添加新的云盘。';

  @override
  String get localDisk => '本地盘';

  @override
  String get name => '名称';

  @override
  String get optionalUseOneClickAuthorizationBelow => '可留空，点下方一键授权自动获取';

  @override
  String get folderId => '目录 ID';

  @override
  String get rootOrAFolderId => 'root (或指定文件夹 ID)';

  @override
  String get fullCookieFromPanQuarkCn => 'pan.quark.cn 完整 Cookie';

  @override
  String get folderFid => '目录 fid';

  @override
  String get n0IsTheRootFolder => '0 表示根目录';

  @override
  String get accessTokenOrFillInRefresh => 'Access Token (或填下方 Refresh)';

  @override
  String get optionalUsedForAutomaticRefresh => '可选，用于自动刷新';

  @override
  String get optionalLongLivedRefreshToken10 => '可选，10年长效刷新令牌';

  @override
  String get path => '路径';

  @override
  String get url => '地址';

  @override
  String get username => '用户名';

  @override
  String get filesAreSavedInThisAccount =>
      '文件保存在服务器数据目录中属于当前账号的文件夹（由服务端 DROPDRAWER_LOCAL_STORAGE 决定）。';

  @override
  String get newCloudUploadsUseTheDefault => '新上传至云端的文件会使用默认存储。';

  @override
  String connectionOk(Object msg) {
    return '连通正常: $msg';
  }

  @override
  String connectionFailed(Object msg) {
    return '连通失败: $msg';
  }

  @override
  String get defaultStorageUpdated => '已更新默认存储';

  @override
  String switchDefaultStorageFailed(Object e) {
    return '切换默认存储失败：$e';
  }

  @override
  String get configuredShort => '已配置';

  @override
  String get addStorageShort => '添加云盘';

  @override
  String get noStorageYetSwitchToAdd => '还没有存储策略，切换到「添加云盘」直连配置。';

  @override
  String tapToEditNote(Object defaultNote) {
    return '点按存储项可编辑。$defaultNote';
  }

  @override
  String get noStorage => '暂无云盘';

  @override
  String get defaultLabel => '默认';

  @override
  String get setAsDefault => '设为默认';

  @override
  String get edit => '编辑';

  @override
  String get testConnection => '测试连通性';

  @override
  String get delete => '删除';

  @override
  String get typeLabel => '类型';

  @override
  String get storageType => '云盘类型';

  @override
  String get storageBack => '云盘';

  @override
  String get connection => '连接信息';

  @override
  String callbackUrlHint(Object serverUrl) {
    return '回调地址请填：$serverUrl/api/oauth/google/callback';
  }

  @override
  String get useAsDefaultTransferStorage => '设为默认中转存储';

  @override
  String get authorizeGoogleDriveInBrowser => '在浏览器中授权 Google Drive';

  @override
  String get iAlreadyHaveARefreshToken => '已有 Refresh Token，直接保存';

  @override
  String get saving => '正在保存…';

  @override
  String get save => '保存';

  @override
  String get noStorageYetUseAddStorage => '还没有存储，点击上方「添加云盘」开始配置';

  @override
  String cantReadStorage(Object e) {
    return '无法读取存储配置：$e';
  }

  @override
  String get storageNameCanTBeEmpty => '存储名称不能为空';

  @override
  String get theCapacityLimitMustBeA => '容量上限必须为正整数';

  @override
  String get storageSettingsSaved => '已保存存储配置';

  @override
  String saveFailedFull(Object e) {
    return '保存失败：$e';
  }

  @override
  String get leaveTheCapacityLimitEmptyFor => '容量上限留空表示不限。';

  @override
  String get leaveFieldsEmptyToKeepThe => '留空保留现有凭据。更换存储位置可使用「添加云盘」。';

  @override
  String get limitBytes => '上限（字节）';

  @override
  String get saveChanges => '保存修改';

  @override
  String get storageLocation => '存储位置';

  @override
  String get authorizeGoogleDriveInBrowserOne => '浏览器一键授权 Google Drive';

  @override
  String get alreadyHaveARefreshTokenSave => '已有 Refresh Token？直接保存';

  @override
  String get saveStorage => '保存云盘配置';

  @override
  String get localDiskFull => '本地磁盘';

  @override
  String get p2pEndToEndOnThis => '仅本机 P2P 端到端直连 · 不占服务器与云盘';

  @override
  String policyAlwaysUploadShort(Object defaultStorageBackendName) {
    return '直接上传至「$defaultStorageBackendName」· 离线可下';
  }

  @override
  String policySmartShort(Object value) {
    return '小于 ${value}MB 自动云存 · 大文件纯 P2P 直连';
  }

  @override
  String get dockedToTheLeftSideOf => '已停靠到屏幕左侧';

  @override
  String get dockedToTheRightSideOf => '已停靠到屏幕右侧';

  @override
  String transfersInProgress(int active) {
    return '还有 $active 项传输正在进行';
  }

  @override
  String get quittingInterruptsTheCurrentTransfersUnfinished =>
      '退出软件会中断当前传输（下次打开时未完成的云盘上传会自动续传）。是否仍要退出？';

  @override
  String get quitAnyway => '仍要退出';

  @override
  String get keepRunningInBackground => '后台继续';

  @override
  String get clearAll => '清空全部';

  @override
  String clearAllMessage(int itemsLength) {
    return '将清理列表中的 $itemsLength 项内容及其在服务器或网盘的副本。本机原文件会保留。';
  }

  @override
  String get clear => '清空';

  @override
  String filePickerFailed(Object e) {
    return '打开文件选择器失败: $e';
  }

  @override
  String photoPickerFailed(Object e) {
    return '打开相册失败: $e';
  }

  @override
  String get screenshotPastedAndSyncedToThe => '已粘贴截图并同步到抽屉';

  @override
  String pastedFiles(int pathsLength) {
    return '已粘贴 $pathsLength 个文件到抽屉';
  }

  @override
  String get foldersCanTBePastedDirectly => '暂不支持直接粘贴文件夹，请先压缩或选择具体文件';

  @override
  String get theClipboardIsEmptyYouCan => '剪贴板为空（支持粘贴文件、截图或文本）';

  @override
  String clipboardReadFailed(Object e) {
    return '读取剪贴板失败: $e';
  }

  @override
  String get add => '添加';

  @override
  String get releaseToDropIntoTheDrawer => '松手放入跨端抽屉';

  @override
  String get moveDrawer => '拖动抽屉';

  @override
  String get dragHereToDropIntoThe => '拖到这儿，放入跨端抽屉';

  @override
  String get chooseFiles => '选取文件';

  @override
  String get photoLibrary => '照片图库';

  @override
  String get paste => '粘贴';

  @override
  String get select => '选择';

  @override
  String get downloadAll => '全部下载';

  @override
  String get devicesP2p => '设备与 P2P';

  @override
  String get signOut => '退出登录';

  @override
  String selectedCount(Object selectedIdsLength) {
    return '已选 $selectedIdsLength 项';
  }

  @override
  String get more => '更多';

  @override
  String get deselectAll => '取消全选';

  @override
  String get selectAll => '全选';

  @override
  String get done => '完成';

  @override
  String get searchDropdrawer => '在 DropDrawer 中搜索';

  @override
  String get closeSearch => '关闭搜索';

  @override
  String get clearSearch => '清除';

  @override
  String get connecting => '正在连接…';

  @override
  String devicesOnline(int onlineDeviceCount) {
    return '$onlineDeviceCount 台设备在线';
  }

  @override
  String itemsCount(int itemsLength) {
    return '$itemsLength 项';
  }

  @override
  String get all => '全部';

  @override
  String get text => '文本';

  @override
  String get search => '搜索';

  @override
  String statusFiltered(
    Object status,
    Object visibleItemsLength,
    Object itemsLength,
  ) {
    return '$status · 筛选 $visibleItemsLength/$itemsLength';
  }

  @override
  String statusItems(Object status, int itemsLength) {
    return '$status · $itemsLength 项';
  }

  @override
  String get saveToCloudAction => '存到云盘';

  @override
  String devicesOnlineShort(Object onlineDeviceCount) {
    return '$onlineDeviceCount 设备在线';
  }

  @override
  String get pinnedOpenClickToHideAutomatically => '已固定展开（点击开启离开自动隐藏）';

  @override
  String get hidesAutomaticallyWhenYouLeaveClick => '离开自动隐藏（点击固定展开）';

  @override
  String get collapseToEdgeEsc => '收起到边缘 (Esc)';

  @override
  String get switchToARegularWindow => '切换为常规窗口';

  @override
  String get switchToTheEdgeDrawer => '切换为边缘抽屉';

  @override
  String get cloudStorageTransferStorage => '云盘与存储';

  @override
  String get deviceStatus => '设备与 P2P';

  @override
  String get clearDrawer => '清空抽屉';

  @override
  String get dockRight => '停靠右侧';

  @override
  String get dockLeft => '停靠左侧';

  @override
  String get quit => '退出应用';

  @override
  String get releaseToDropIntoTheDrawer2 => '松开即可放入抽屉';

  @override
  String dropPickOrPaste(Object pasteShortcutLabel) {
    return '拖入、选取或 $pasteShortcutLabel 粘贴';
  }

  @override
  String smartPasteTooltip(Object pasteShortcutLabel) {
    return '智能粘贴文件 / 截图 / 文本 ($pasteShortcutLabel)';
  }

  @override
  String smartPolicyShort(Object value) {
    return '智能(<${value}M上云)';
  }

  @override
  String get policyP2pOnly => '纯 P2P 直连';

  @override
  String get alwaysSaveToCloud => '强制存云盘';

  @override
  String selectAllCount(Object visibleItemsLength) {
    return '全选 ($visibleItemsLength)';
  }

  @override
  String filteredResults(Object visibleItemsLength, Object itemsLength) {
    return '筛选结果 · $visibleItemsLength/$itemsLength';
  }

  @override
  String drawerItemsCount(int itemsLength) {
    return '抽屉内容 · $itemsLength 项';
  }

  @override
  String get multiSelect => '多选';

  @override
  String get confirmClear => '确认清空';

  @override
  String get searchFileNamesOrText => '搜索文件名或文本...';

  @override
  String removedItem(Object itemName) {
    return '已移出「$itemName」';
  }

  @override
  String get undo => '撤销';

  @override
  String get shareAction => '分享';

  @override
  String get copy => '复制';

  @override
  String copiedFiles(int localSelectedPathsLength, Object pasteShortcutLabel) {
    return '已复制 $localSelectedPathsLength 个文件，可直接 $pasteShortcutLabel 粘贴';
  }

  @override
  String removeCount(Object count) {
    return '移出($count)';
  }

  @override
  String get nothingHereYet => '暂无内容';

  @override
  String get theDrawerIsEmpty => '抽屉是空的';

  @override
  String get tapAddAtTheBottomRight =>
      '点右下角「添加」选取文件、照片或粘贴内容\n也可在其他 App 中「分享 → DropDrawer」发送';

  @override
  String get tapAtTheBottomRightTo =>
      '点右下角「+」选取文件、照片或粘贴内容\n也可在其他 App 中「分享 → DropDrawer」发送';

  @override
  String get dragAFileOrTextNear => '拖起文件或文本靠近悬浮引导条\n点击边缘手柄展开 · 拖动可调整上下或左右停靠';

  @override
  String get noMatches => '没有匹配的内容';

  @override
  String get thisDeviceSuffix => '（本机）';

  @override
  String get online => '在线';

  @override
  String get offline => '离线';

  @override
  String get thisDeviceSP2pNode => '本机 P2P 节点';

  @override
  String get irohQuicNodeRunningDirectLan =>
      'iroh QUIC 节点运行中：局域网与公网直连优先，必要时经加密中继。';

  @override
  String get theP2pEngineIsnTLoaded => 'P2P 引擎未加载，传输只能经过服务器和云盘。';

  @override
  String get nodeStatus => '节点状态';

  @override
  String get running => '运行中';

  @override
  String get notLoaded => '未加载';

  @override
  String get nodeIdCopied => '已复制 Node ID';

  @override
  String get devicesOnThisAccount => '同账号设备';

  @override
  String sameNameOffline(Object sameNameOfflineLength) {
    return '同名离线设备（$sameNameOfflineLength）';
  }

  @override
  String get oldRecordsLeftWhenTheSame => '同一台设备重装或重新登录后留下的旧记录。';

  @override
  String get signedInDevicesP2pNodes => '设备与 P2P';

  @override
  String get irohQuicP2pNodeRunningOn => '本机 iroh QUIC P2P 节点运行中';

  @override
  String get p2pEngineNotLoaded => 'P2P 引擎未加载';

  @override
  String get thisDeviceSuffixShort => ' (本机)';

  @override
  String get irohP2pReadyDirectLanAnd => 'iroh P2P 就绪 · 局域网与公网直连优先';

  @override
  String get runningInCloudRelayMode => '当前运行在云端中转模式';

  @override
  String get addingToTheDrawer => '正在加入抽屉…';

  @override
  String get justNow => '刚刚';

  @override
  String minutesAgo(int diffInMinutes) {
    return '$diffInMinutes 分钟前';
  }

  @override
  String hoursAgo(int diffInHours) {
    return '$diffInHours 小时前';
  }

  @override
  String get yesterday => '昨天';

  @override
  String p2pDirectPlus(Object value) {
    return 'P2P 直连 + $value';
  }

  @override
  String get general => '通用';

  @override
  String get language => '语言';

  @override
  String get languageSystem => '跟随系统';

  @override
  String get languageFooter => '跟随系统时，系统语言为中文则显示中文，其他语言显示英文。';

  @override
  String get nativeTrayToggle => '展开 / 收起';

  @override
  String get nativeRegularWindow => '常规窗口';

  @override
  String get nativeEdgeDrawer => '边缘抽屉';

  @override
  String nativeQuitActiveTitle(Object count) {
    return '还有 $count 项传输正在进行';
  }

  @override
  String get nativeQuitActiveMessage =>
      '退出软件会中断当前传输，下次打开软件时未完成的云盘上传会自动续传。是否仍要退出？';

  @override
  String get nativePickFilesTitle => '选择要放入抽屉的文件或文件夹';

  @override
  String get nativePickFilesPrompt => '放入抽屉';

  @override
  String get nativePickFolderTitle => '选择默认下载保存目录';

  @override
  String get nativePickFolderPrompt => '选择此目录';

  @override
  String get accountSecurity => '账号与安全';

  @override
  String get accountSectionFooter => '修改密码会让其他设备下线；注销账号会永久删除所有云端文件、外链和设备记录。';

  @override
  String get currentAccount => '当前账号';

  @override
  String get boundEmail => '绑定邮箱';

  @override
  String get emailNotBound => '未绑定';

  @override
  String get emailVerifiedTag => '已验证';

  @override
  String get googleAccountLinked => '已关联 Google';

  @override
  String get changePassword => '修改密码';

  @override
  String get setPassword => '设置密码';

  @override
  String get changePasswordSubtitle => '修改后其他设备需要重新登录';

  @override
  String get setPasswordSubtitle => '为 Google 账号设置登录密码';

  @override
  String get currentPassword => '当前密码';

  @override
  String get confirmNewPassword => '确认新密码';

  @override
  String get newPasswordHint => '至少 6 位';

  @override
  String get passwordsDoNotMatch => '两次输入的新密码不一致';

  @override
  String get passwordUpdated => '密码已更新，其他设备已下线';

  @override
  String get passwordSetSuccess => '密码已设置';

  @override
  String get bindEmail => '绑定邮箱';

  @override
  String get changeEmail => '更换邮箱';

  @override
  String get bindEmailSubtitle => '用于邮箱登录和找回密码';

  @override
  String get emailAddressLabel => '邮箱地址';

  @override
  String get verificationCodeLabel => '6 位验证码';

  @override
  String resendCodeCountdown(int seconds) {
    return '${seconds}s 后重发';
  }

  @override
  String get verificationCodeSent => '验证码已发送到邮箱';

  @override
  String get emailBoundSuccess => '邮箱绑定成功';

  @override
  String get deleteAccount => '注销账号';

  @override
  String get deleteAccountSubtitle => '永久删除账号与全部数据，无法恢复';

  @override
  String get deleteAccountWarning =>
      '注销后将立即永久删除你的账号、全部抽屉记录、云端文件、外链分享与设备信息，且无法恢复。';

  @override
  String get enterPasswordToDelete => '输入当前密码以确认';

  @override
  String enterUsernameToDelete(String username) {
    return '输入用户名「$username」以确认';
  }

  @override
  String get confirmDeleteAccount => '确认永久注销';

  @override
  String get accountDeletedBanner => '账号已永久注销';

  @override
  String get removeItemTitle => '移出此项？';

  @override
  String removeItemMessage(String itemName) {
    return '将从抽屉中移出「$itemName」。本机原文件会保留。';
  }

  @override
  String get removeSelectedTitle => '移出已选内容？';

  @override
  String removeSelectedMessage(int count) {
    return '将从抽屉中移出已选的 $count 项内容。本机原文件会保留。';
  }

  @override
  String get p2pRelay => 'P2P 中继';

  @override
  String get p2pNativeLibNotLoaded => 'P2P 原生库未加载，可通过云端传输文件';

  @override
  String p2pInitWarning(Object e) {
    return 'P2P 初始化警告：$e';
  }

  @override
  String downloadedVia(String transport) {
    return '已通过 $transport 下载';
  }

  @override
  String get termsAgreePrefix => '我已阅读并同意';

  @override
  String get termsOfService => '服务条款';

  @override
  String get acceptTermsFirst => '请先阅读并同意服务条款';

  @override
  String get exportDiagnostics => '导出诊断日志';

  @override
  String get exportDiagnosticsSubtitle => '日志只保存在本机，不会自动上传；导出后由你决定发给谁';

  @override
  String get diagnosticsSaved => '诊断日志已保存到下载文件夹';

  @override
  String get termsUpdated => '服务条款已更新';

  @override
  String get termsUpdatedBody => '请阅读新版条款并确认同意。';

  @override
  String get termsView => '查看';

  @override
  String get termsAgree => '同意';

  @override
  String diagnosticsFailed(Object e) {
    return '导出诊断日志失败: $e';
  }

  @override
  String get pairSignInWithAnotherDevice => '用已登录的设备扫码登录';

  @override
  String get pairScanWithSignedInDevice => '在已登录的手机或电脑上扫描二维码，或输入下面的配对码';

  @override
  String get pairWaiting => '等待批准';

  @override
  String get pairApproveTitle => '批准新设备登录';

  @override
  String get pairEnterCode => '输入新设备上显示的 6 位配对码';

  @override
  String get pairContinue => '继续';

  @override
  String get pairCodeNotFound => '配对码不存在或已过期';

  @override
  String get pairTooManyAttempts => '尝试次数过多，请稍后再试';

  @override
  String get pairAllowHint => '只批准你自己正在使用的设备。它登录后可以看到你抽屉里的全部内容。';

  @override
  String get pairAllow => '允许';

  @override
  String get pairApproved => '已允许新设备登录';

  @override
  String pairExpiresIn(int seconds) {
    return '$seconds 秒后刷新';
  }

  @override
  String pairAllowDevice(String name) {
    return '允许「$name」登录你的账号？';
  }

  @override
  String pairFailed(Object e) {
    return '配对失败: $e';
  }

  @override
  String get pairSignInWithQr => '扫码登录';

  @override
  String get pairEnterServerFirst => '请先填写服务器地址';

  @override
  String get pairSignInFirst => '请先登录，再扫描新设备的登录二维码';

  @override
  String get pairOtherServer => '这个二维码属于另一台服务器，无法在这里批准';

  @override
  String get pairApproveFooter => '新设备登录时选「扫码登录」，用相机扫描它显示的二维码，或在这里输入配对码。';

  @override
  String get allDevices => '全部设备';

  @override
  String get change => '更改';

  @override
  String get sendToDevicesTitle => '发给指定设备';

  @override
  String get sendToDevicesHint =>
      '之后添加的文件和文字只出现在选中的设备上，发送设备自己也能看到。重新打开应用后恢复为全部设备。';

  @override
  String get noOtherDevices => '这个账号还没有其他设备';

  @override
  String get sendToAllDevices => '恢复发给全部设备';

  @override
  String sentToDevices(String names) {
    return '已发给 $names';
  }

  @override
  String sendingOnlyTo(String names) {
    return '只发给：$names';
  }

  @override
  String sendToTooltip(String names) {
    return '发给：$names';
  }

  @override
  String get pickupCode => '取件码';

  @override
  String get enterPickupCode => '输入取件码';

  @override
  String get pickupCodeNotFound => '取件码不存在、已过期或已被使用';

  @override
  String get pickupCodeCopied => '已复制取件码';

  @override
  String pickupFailed(Object e) {
    return '取件码操作失败: $e';
  }

  @override
  String pickupCodeHint(int minutes, String url) {
    return '$minutes 分钟内有效，只能用一次。对方在 DropDrawer 里选「输入取件码」，或打开 $url 输入。';
  }

  @override
  String get anotherDevice => '另一台设备';

  @override
  String get aTextSnippet => '一段文字';

  @override
  String shareDownloadedCount(int count) {
    return '你的外链被下载了（第 $count 次）';
  }

  @override
  String shareDownloadedNamed(String name, int count) {
    return '「$name」的外链被下载了（第 $count 次）';
  }

  @override
  String itemDeliveredTo(String name, String device) {
    return '「$name」已送达 $device';
  }

  @override
  String get clipboardSync => '剪贴板同步';

  @override
  String get clipboardSyncHint =>
      '在这台电脑上复制的文字会实时发到你其他在线的设备，别处复制的文字也会写进这里的剪贴板。服务器只转发，不保存。';

  @override
  String get clipboardSyncPhoneHint => '打开应用时，其他设备上复制的文字会写进这里的剪贴板。服务器只转发，不保存。';

  @override
  String get systemNotifications => '系统通知';

  @override
  String get systemNotificationsHint => 'DropDrawer 不在前台时，用系统通知提醒新内容、送达和外链下载。';

  @override
  String clipboardFrom(String device) {
    return '已收到 $device 复制的文字';
  }

  @override
  String get next => '下一步';

  @override
  String get skip => '跳过';

  @override
  String get getStarted => '开始使用';

  @override
  String get useYourOwnServer => '使用自己的服务器';

  @override
  String get onboardingDropTitle => '把东西放进抽屉';

  @override
  String get onboardingDropBodyDesktop =>
      '在各台设备登录同一服务器上的同一账号，再将文件或文字拖进抽屉。只在局域网传文件？无需登录，选择「附近设备」即可。';

  @override
  String get onboardingDropBodyPhone =>
      '在各台设备登录同一服务器上的同一账号，分享文件时选择 DropDrawer。也可以免登录使用「附近设备」。';

  @override
  String get onboardingDirectTitle => '直连优先，云端兜底';

  @override
  String get onboardingDirectBody =>
      '两台设备在线时优先直传。对方离线时，需先启用云存储并完成上传。使用「附近设备」时，双方需在同一局域网，由接收方开启可见并确认。';

  @override
  String get onboardingShareTitle => '在电脑上也装一个';

  @override
  String get onboardingShareBody => '电脑端登录时选「扫码登录」，用这台手机扫一下就能登录，不用再输密码。';

  @override
  String get onboardingHotkeyTitle => '随时呼出抽屉';

  @override
  String get grantAccessibility => '授予辅助功能权限';

  @override
  String onboardingHotkeyBodyMac(String hotkey) {
    return '按 $hotkey 打开抽屉。全局快捷键需要「辅助功能」权限，你也可以稍后在偏好设置里开启。';
  }

  @override
  String onboardingHotkeyBody(String hotkey) {
    return '按 $hotkey 打开抽屉。关掉窗口后它会留在系统托盘里。';
  }

  @override
  String get serverLinkWhileSignedIn => '已经登录了。要换服务器，请先退出登录再扫码。';

  @override
  String serverLinkApplied(String server) {
    return '已填入服务器 $server';
  }

  @override
  String get nearby => '附近';

  @override
  String get nearbyNoAccount => '不登录，传给附近的设备';

  @override
  String get nearbyVisibility => '谁能发给我';

  @override
  String get lanVisibilityOff => '不接收';

  @override
  String get lanVisibilityTenMinutes => '所有人（10 分钟）';

  @override
  String get lanVisibilityEveryone => '所有人';

  @override
  String get nearbyHint =>
      '同一个 Wi-Fi 下打开 DropDrawer 的设备会显示在这里，不需要登录。对方确认后才会开始传，文件不经过服务器。';

  @override
  String get nearbyDevices => '附近的设备';

  @override
  String get nearbySearching => '正在找附近的设备…';

  @override
  String get nearbyNotSupported => '这个版本的传输组件不支持附近传输。';

  @override
  String get nearbyReceived => '收到的文件';

  @override
  String get nearbySendFiles => '发送文件';

  @override
  String get nearbyDropHint => '把文件拖到设备上，或点击「发送文件」。对方确认后才开始传输。';

  @override
  String nearbyDropTo(String name) {
    return '松开发给 $name';
  }

  @override
  String get nearbyDropFailed => '无法读取拖入的文件，请点击「发送文件」重新选择。';

  @override
  String get accept => '接收';

  @override
  String get decline => '拒绝';

  @override
  String get nearbyOffers => '等你确认';

  @override
  String lanOfferArrived(String name, int count) {
    return '$name 想发给你 $count 个文件';
  }

  @override
  String lanAccepted(String name) {
    return '$name 已接收，正在传输';
  }

  @override
  String lanDeclined(String name) {
    return '$name 没有接收';
  }

  @override
  String lanSendFailed(Object error) {
    return '附近传输失败：$error';
  }

  @override
  String lanWaitingFor(String name) {
    return '等待 $name 确认…';
  }

  @override
  String lanReceived(String name) {
    return '已收到「$name」';
  }

  @override
  String lanOfferFiles(int count, String size) {
    return '$count 个文件 · $size';
  }

  @override
  String experimentalKind(String name) {
    return '$name（实验性）';
  }

  @override
  String get experimentalStorageNote =>
      '夸克网盘和百度网盘用的是非官方接口，网盘改版后可能突然无法上传或下载。重要文件请用 S3、WebDAV 或 Google Drive。';

  @override
  String get teams => '团队';

  @override
  String get personalDrawer => '我的抽屉';

  @override
  String teamDrawerLabel(String name) {
    return '团队：$name';
  }

  @override
  String get manageTeams => '管理团队…';

  @override
  String get createTeam => '新建团队';

  @override
  String get joinTeam => '加入团队';

  @override
  String get teamCreateAction => '创建';

  @override
  String get teamJoinAction => '加入';

  @override
  String get teamName => '团队名称';

  @override
  String get teamInviteHint => '粘贴邀请链接或邀请码';

  @override
  String get teamInviteInvalid => '邀请链接无效，或不属于当前服务器';

  @override
  String get teamActionFailed => '操作失败，请稍后再试';

  @override
  String addedToTeam(String name) {
    return '已放进团队「$name」';
  }

  @override
  String joinedTeam(String name) {
    return '已加入团队「$name」';
  }

  @override
  String get noTeamsYet => '还没有团队。新建一个团队，或用别人发来的邀请链接加入。';

  @override
  String teamSummary(int count, String role) {
    return '$count 位成员 · $role';
  }

  @override
  String get openTeamDrawer => '打开团队抽屉';

  @override
  String get viewingTeamDrawer => '正在查看这个团队的抽屉';

  @override
  String get teamMembers => '成员';

  @override
  String get inviteMember => '邀请成员';

  @override
  String get inviteAdmin => '邀请管理员';

  @override
  String get teamInviteCopied => '邀请链接已复制：72 小时内有效，只能用一次';

  @override
  String get makeAdmin => '设为管理员';

  @override
  String get makeMember => '设为成员';

  @override
  String get transferOwnership => '转让所有权';

  @override
  String transferOwnershipConfirm(String name) {
    return '把团队转让给 $name？你会变成管理员。';
  }

  @override
  String get removeFromTeam => '移出团队';

  @override
  String removeMemberConfirm(String name) {
    return '把 $name 移出团队？已经放进团队抽屉的条目会保留。';
  }

  @override
  String get leaveTeam => '退出团队';

  @override
  String leaveTeamConfirm(String name) {
    return '退出「$name」？之后将看不到这个团队的抽屉。';
  }

  @override
  String get renameTeam => '重命名团队';

  @override
  String get deleteTeam => '删除团队';

  @override
  String deleteTeamConfirm(String name) {
    return '删除「$name」？团队抽屉里的所有条目和云端副本都会被删除，无法恢复。';
  }

  @override
  String get teamActivity => '团队动态';

  @override
  String get teamItemsNote => '团队所有者可开启团队加密。新设备需要管理员授权。';

  @override
  String teamYou(String name) {
    return '$name（你）';
  }

  @override
  String addedByMember(String name) {
    return '$name 放入';
  }

  @override
  String get teamRoleOwner => '所有者';

  @override
  String get teamRoleAdmin => '管理员';

  @override
  String get teamRoleMember => '成员';

  @override
  String get auditTeamCreate => '创建了团队';

  @override
  String get auditTeamRename => '重命名了团队';

  @override
  String get auditInviteCreate => '创建了邀请';

  @override
  String get auditMemberJoin => '加入了团队';

  @override
  String get auditMemberLeave => '退出了团队';

  @override
  String get auditMemberRemove => '移出了成员';

  @override
  String get auditMemberRole => '修改了成员角色';

  @override
  String get auditItemAdd => '放入了条目';

  @override
  String get auditItemRemove => '移出了条目';

  @override
  String get auditShareCreate => '创建了外链';

  @override
  String get auditOther => '进行了操作';

  @override
  String teamStorageNotice(String name) {
    return '团队「$name」的存储：团队里的文件上传到这里。';
  }

  @override
  String teamStorageReadOnly(String name) {
    return '团队「$name」的存储：团队里的文件上传到这里。只有团队管理员可以修改。';
  }

  @override
  String get auditStorageCreate => '添加了团队存储';

  @override
  String get auditStorageDelete => '移除了团队存储';

  @override
  String get billingTitle => '套餐与用量';

  @override
  String get billingCurrentPlan => '当前套餐';

  @override
  String get billingNoPlan => '未开通套餐';

  @override
  String billingValidUntil(String date) {
    return '有效期至 $date';
  }

  @override
  String billingEndsOn(String date) {
    return '不再续费，$date 结束';
  }

  @override
  String get billingManage => '管理订阅';

  @override
  String get billingUsage => '用量';

  @override
  String billingUsedOf(String used, String max) {
    return '$used / $max';
  }

  @override
  String get billingCloudStorage => '云端存储';

  @override
  String get billingItems => '抽屉条目';

  @override
  String get billingDevices => '设备';

  @override
  String get billingOwnedTeams => '创建的团队';

  @override
  String get billingRelayTraffic => '本月中继流量';

  @override
  String get billingUpgrade => '升级';

  @override
  String billingPrice(String price, String days) {
    return '$price / $days 天';
  }

  @override
  String get billingPayWith => '选择付款方式';

  @override
  String get billingProviderCard => '银行卡（Stripe）';

  @override
  String get billingProviderAlipay => '支付宝';

  @override
  String get billingProviderWechat => '微信支付';

  @override
  String get billingFinishInBrowser => '请在浏览器里完成付款，付款后套餐会自动生效';

  @override
  String get billingManageOnWeb => '套餐只能在网页端购买和管理。';

  @override
  String get billingView => '查看';

  @override
  String get brandTitle => '分享页品牌';

  @override
  String get brandPageSection => '分享页';

  @override
  String get brandName => '显示名称';

  @override
  String get brandAccent => '主色（#RRGGBB）';

  @override
  String get brandBackground => '背景色（#RRGGBB）';

  @override
  String get brandLogo => 'Logo';

  @override
  String get brandLogoChoose => '选择 Logo';

  @override
  String get brandLogoReplace => '更换 Logo';

  @override
  String get brandLogoHint => 'PNG、JPEG 或 WebP，不超过 256 KB';

  @override
  String get brandLogoRemove => '移除 Logo';

  @override
  String get brandLogoTooLarge => 'Logo 不能超过 256 KB';

  @override
  String get brandDomain => '自定义域名';

  @override
  String get brandDomainLabel => '域名';

  @override
  String get brandDomainHint =>
      '把域名解析到本服务器并配置好 HTTPS 后，团队成员分享的链接也可以用这个域名打开。这个域名只显示本团队的分享。';

  @override
  String get brandSave => '保存';

  @override
  String get brandSaved => '分享页品牌已保存';

  @override
  String get brandColorInvalid => '颜色格式应为 #RRGGBB';

  @override
  String get brandNotInPlan => '团队所有者的套餐不含品牌页，升级后可以设置。';

  @override
  String get auditBrandingUpdate => '修改了分享页品牌';

  @override
  String get auditBrandingLogo => '修改了分享页 Logo';

  @override
  String get e2eeNeedsKey => '这台设备还没有端到端加密密钥，请先在「端到端加密」里批准或输入恢复码';

  @override
  String get e2eeTitle => '端到端加密';

  @override
  String get e2eeIntro =>
      '开启后，新放进个人抽屉的文件、文件名、文字和缩略图在本机加密后再上传，服务器只存密文；剪贴板同步也只传密文。大小和时间仍是明文。';

  @override
  String get e2eeUnavailable => '这个版本或服务器不支持端到端加密';

  @override
  String get e2eeOff => '未开启';

  @override
  String get e2eeOn => '已开启';

  @override
  String get e2eeLocked => '已开启，这台设备还没有密钥';

  @override
  String get e2eeTurnOn => '开启端到端加密';

  @override
  String get e2eeTurnOnConfirm =>
      '开启后会生成一个恢复码。丢失所有设备又没有恢复码时，加密内容将无法找回，服务器也帮不了你。';

  @override
  String get e2eeRecoveryCodeTitle => '保存恢复码';

  @override
  String get e2eeRecoveryCodeBody => '把下面的恢复码抄下来或存进密码管理器。它只显示这一次。';

  @override
  String get e2eeRecoveryCodeSaved => '我已保存';

  @override
  String get e2eeEnterRecovery => '输入恢复码';

  @override
  String get e2eeRecoveryHint => '56 位字母和数字，可以带空格或连字符';

  @override
  String get e2eeRecoveryWrong => '恢复码不正确';

  @override
  String get e2eeUnlocked => '这台设备已拿到加密密钥';

  @override
  String get e2eeWaitingDevices => '等待批准的设备';

  @override
  String get e2eeApprove => '批准';

  @override
  String get e2eeApproveConfirm => '只批准你自己的设备。确认后这台设备可以解开所有加密内容。';

  @override
  String e2eeApproved(String name) {
    return '已把密钥交给 $name';
  }

  @override
  String get e2eeLockedHint => '在另一台已有密钥的设备上打开「端到端加密」批准这台设备，或输入恢复码。';

  @override
  String get e2eeLockedItem => '已加密，这台设备还没有密钥';

  @override
  String get e2eeTrustNote => '加密条目的外链在浏览器里解密，密钥只在链接里；它们不能用取件码和外部预览服务。';

  @override
  String e2eePairFingerprint(String code) {
    return '核对安全码：$code';
  }

  @override
  String get e2eePairFingerprintHint => '确认新设备上显示的安全码相同，再批准。';

  @override
  String e2eeFailed(Object error) {
    return '端到端加密操作失败：$error';
  }

  @override
  String get e2eeTextItemName => '文字';

  @override
  String get e2eeShareNeedsKey =>
      '这台设备还没有加密密钥，不能为加密条目生成外链。请先在「端到端加密」里恢复或批准这台设备。';

  @override
  String get e2eeLockedFileName => '加密文件';

  @override
  String e2eeBundleName(String name, int count) {
    return '$name 等 $count 项';
  }

  @override
  String get e2eeKeyChangedRefresh => '加密密钥刚被另一台设备更换，请稍后再试';

  @override
  String get e2eeRotate => '更换加密密钥';

  @override
  String get e2eeRotateBody =>
      '生成新的账号密钥和恢复码，旧恢复码随即作废。取消勾选的设备会失去密钥，要重新批准才能打开加密内容。已有外链仍能打开，但这台设备不能再复制它们的完整地址。';

  @override
  String get e2eeRotateKeep => '保留这些设备：';

  @override
  String get e2eeRotateDone => '加密密钥已更换';

  @override
  String e2eeThisDevice(String name) {
    return '$name（这台设备）';
  }

  @override
  String aiDeliveryMcpAdded(String tools) {
    return '已在 $tools 里添加 MCP 服务。';
  }

  @override
  String get aiDeliveryCopyMcp => '复制 MCP 配置';

  @override
  String get aiDeliveryMcpCopied => '已复制 MCP 配置，粘贴到 AI 工具的 mcpServers 设置里即可。';

  @override
  String get hideInFullscreen => '全屏应用时隐藏';

  @override
  String get hideInFullscreenHint => '打游戏或全屏看视频时隐藏屏幕边缘手柄，退出全屏后自动恢复';
}
