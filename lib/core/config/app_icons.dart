// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:lucide_icons/lucide_icons.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

/// Semantic icon mapping layer using Lucide Icons.
///
/// All icon references in the app go through this class.
/// Future icon changes (e.g., switching icon sets) only touch this file.
///
/// Lucide icons use consistent 1.5px strokes and 24x24 viewbox,
/// giving the app a clean, modern aesthetic.
class AppIcons {
  AppIcons._();

  // ============ Navigation / UI Chrome ============

  static const IconData close = LucideIcons.x;
  static const IconData chevronRight = LucideIcons.chevronRight;
  static const IconData chevronLeft = LucideIcons.chevronLeft;
  static const IconData chevronUp = LucideIcons.chevronUp;
  static const IconData chevronDown = LucideIcons.chevronDown;
  static const IconData arrowBack = LucideIcons.arrowLeft;
  static const IconData arrowForward = LucideIcons.chevronRight;
  static const IconData arrowDropDown = LucideIcons.chevronDown;
  static const IconData moreVert = LucideIcons.moreVertical;
  static const IconData menu = LucideIcons.menu;
  static const IconData search = LucideIcons.search;
  static const IconData searchOff = LucideIcons.searchX;
  static const IconData add = LucideIcons.plus;
  static const IconData remove = LucideIcons.minus;
  static const IconData check = LucideIcons.check;
  static const IconData checkCheck = LucideIcons.checkCheck;
  static const IconData minimize = LucideIcons.minus;
  static const IconData gridView = LucideIcons.layoutGrid;
  static const IconData expandLess = LucideIcons.chevronUp;
  static const IconData expandMore = LucideIcons.chevronDown;

  // ============ Chat / Messaging ============

  static const IconData chat = LucideIcons.messageSquare;
  static const IconData chatBubbleOutline = LucideIcons.messageCircle;

  /// An agent thread under its parent chat; mirror it in right-to-left text.
  static const IconData threadReply = LucideIcons.cornerDownRight;
  static const IconData messageOutlined = LucideIcons.messageSquare;
  static const IconData send = LucideIcons.send;
  static const IconData bot = LucideIcons.bot;
  static const IconData person = LucideIcons.user;
  static const IconData personOutline = LucideIcons.user;
  static const IconData accountCircle = LucideIcons.userCircle;

  // ============ Actions ============

  static const IconData copy = LucideIcons.copy;
  static const IconData contentCopy = LucideIcons.copy;
  static const IconData delete = LucideIcons.trash2;
  static const IconData deleteOutline = LucideIcons.trash2;
  static const IconData deleteForever = LucideIcons.trash2;
  static const IconData edit = LucideIcons.pencil;
  static const IconData editOutlined = LucideIcons.pencil;
  static const IconData share = LucideIcons.share2;
  static const IconData shareOutlined = LucideIcons.share2;
  static const IconData save = LucideIcons.save;
  static const IconData saveAlt = LucideIcons.download;
  static const IconData saveOutlined = LucideIcons.save;
  static const IconData download = LucideIcons.download;
  static const IconData downloadOutlined = LucideIcons.download;
  static const IconData refresh = LucideIcons.refreshCw;
  static const IconData restore = LucideIcons.rotateCcw;
  static const IconData restoreOutlined = LucideIcons.rotateCcw;
  static const IconData openInNew = LucideIcons.externalLink;
  static const IconData openInFull = LucideIcons.maximize2;
  static const IconData paste = LucideIcons.clipboardPaste;
  static const IconData selectAll = LucideIcons.textSelect;
  static const IconData arrowOutward = LucideIcons.arrowUpRight;

  // ============ Files / Media ============

  static const IconData attachFile = LucideIcons.paperclip;
  static const IconData insertDriveFile = LucideIcons.file;
  static const IconData fileUpload = LucideIcons.fileUp;
  static const IconData fileUploadOutlined = LucideIcons.fileUp;
  static const IconData description = LucideIcons.fileText;
  static const IconData descriptionOutlined = LucideIcons.fileText;
  static const IconData textSnippet = LucideIcons.fileText;
  static const IconData picturePdf = LucideIcons.fileText;
  static const IconData image = LucideIcons.image;
  static const IconData imageSearch = LucideIcons.search;
  static const IconData imageNotSupported = LucideIcons.imageOff;
  static const IconData brokenImage = LucideIcons.imageOff;
  static const IconData brokenImageOutlined = LucideIcons.imageOff;
  static const IconData photoLibrary = LucideIcons.image;
  static const IconData cameraAlt = LucideIcons.camera;
  static const IconData tableChart = LucideIcons.table2;
  static const IconData dataObject = LucideIcons.braces;
  static const IconData code = LucideIcons.code2;

  // ============ Folders ============

  static const IconData folder = LucideIcons.folder;
  static const IconData folderOutlined = LucideIcons.folder;
  static const IconData folderOpen = LucideIcons.folderOpen;
  static const IconData folderOpenOutlined = LucideIcons.folderOpen;
  static const IconData folderOff = LucideIcons.folderX;
  static const IconData driveFileMove = LucideIcons.folderInput;

  // ============ Settings / System ============

  static const IconData settings = LucideIcons.settings;
  static const IconData settingsOutlined = LucideIcons.settings;
  static const IconData settingsSuggest = LucideIcons.settings2;
  static const IconData tune = LucideIcons.slidersHorizontal;
  static const IconData tuneOutlined = LucideIcons.slidersHorizontal;
  static const IconData palette = LucideIcons.palette;
  static const IconData paletteOutlined = LucideIcons.palette;
  static const IconData brightness = LucideIcons.sunMoon;
  static const IconData info = LucideIcons.info;
  static const IconData infoOutline = LucideIcons.info;
  static const IconData helpOutline = LucideIcons.helpCircle;
  static const IconData systemUpdate = LucideIcons.download;
  static const IconData update = LucideIcons.refreshCw;
  static const IconData notifications = LucideIcons.bell;

  // ============ Security / Auth ============

  static const IconData lock = LucideIcons.lock;
  static const IconData lockOutline = LucideIcons.lock;
  static const IconData lockOpen = LucideIcons.unlock;
  static const IconData lockOpenOutlined = LucideIcons.unlock;
  static const IconData key = LucideIcons.key;
  static const IconData keyOutlined = LucideIcons.key;
  static const IconData keyOff = LucideIcons.keyRound;
  static const IconData shield = LucideIcons.shield;
  static const IconData shieldOutlined = LucideIcons.shield;
  static const IconData verifiedUser = LucideIcons.shieldCheck;
  static const IconData security = LucideIcons.shieldCheck;
  static const IconData privacyTip = LucideIcons.shieldAlert;
  static const IconData password = LucideIcons.keySquare;
  static const IconData fingerprint = LucideIcons.fingerprint;
  static const IconData visibility = LucideIcons.eye;
  static const IconData visibilityOff = LucideIcons.eyeOff;
  static const IconData visibilityOutlined = LucideIcons.eye;
  static const IconData visibilityOffOutlined = LucideIcons.eyeOff;
  static const IconData pin = LucideIcons.hash;

  /// Push-pin (pin a skill so background learning leaves it alone).
  static const IconData pushPin = LucideIcons.pin;

  /// Crossed-out push-pin (unpin).
  static const IconData pushPinOff = LucideIcons.pinOff;

  static const IconData login = LucideIcons.logIn;
  static const IconData logout = LucideIcons.logOut;

  // ============ Cloud / Sync ============

  static const IconData cloud = LucideIcons.cloud;
  static const IconData cloudDone = LucideIcons.cloudCog;
  static const IconData cloudOff = LucideIcons.cloudOff;
  static const IconData cloudUpload = LucideIcons.uploadCloud;
  static const IconData cloudDownload = LucideIcons.downloadCloud;
  static const IconData cloudQueue = LucideIcons.cloud;
  static const IconData cloudSync = LucideIcons.cloudCog;
  static const IconData cloudSyncOutlined = LucideIcons.cloudCog;
  static const IconData cloudOutlined = LucideIcons.cloud;
  static const IconData sync = LucideIcons.refreshCw;
  static const IconData backup = LucideIcons.hardDrive;
  static const IconData backupOutlined = LucideIcons.hardDrive;

  // ============ Status / Feedback ============

  static const IconData checkCircle = LucideIcons.checkCircle2;
  static const IconData checkCircleOutline = LucideIcons.checkCircle2;
  static const IconData error = LucideIcons.alertCircle;
  static const IconData errorOutline = LucideIcons.alertCircle;
  static const IconData errorOutlineRounded = LucideIcons.alertCircle;
  static const IconData warning = LucideIcons.alertTriangle;
  static const IconData warningAmber = LucideIcons.alertTriangle;
  static const IconData warningAmberOutlined = LucideIcons.alertTriangle;
  static const IconData warningAmberRounded = LucideIcons.alertTriangle;
  static const IconData cancel = LucideIcons.xCircle;
  static const IconData cancelOutlined = LucideIcons.xCircle;
  static const IconData doNotDisturb = LucideIcons.ban;
  static const IconData doNotDisturbOutlined = LucideIcons.ban;

  // ============ Audio / Voice ============

  static const IconData mic = LucideIcons.mic;
  static const IconData micNone = LucideIcons.mic;
  static const IconData volumeUp = LucideIcons.volume2;
  static const IconData volumeOff = LucideIcons.volumeX;
  static const IconData playArrow = LucideIcons.play;
  static const IconData pause = LucideIcons.pause;
  static const IconData stop = LucideIcons.square;
  static const IconData stopCircleOutlined = LucideIcons.stopCircle;

  // ============ Stars / Favorites ============

  static const IconData star = LucideIcons.star;
  static const IconData starBorder = LucideIcons.star;
  static const IconData starRounded = LucideIcons.star;
  static const IconData starOutline = LucideIcons.star;

  // ============ Analytics / Stats ============

  static const IconData analytics = LucideIcons.barChart3;
  static const IconData analyticsOutlined = LucideIcons.barChart3;
  static const IconData barChart = LucideIcons.barChart3;
  static const IconData insightsOutlined = LucideIcons.trendingUp;
  static const IconData functions = LucideIcons.sigma;
  static const IconData speed = LucideIcons.gauge;
  static const IconData speedOutlined = LucideIcons.gauge;
  static const IconData tokenOutlined = LucideIcons.coins;

  // ============ Arrows ============

  static const IconData arrowUp = LucideIcons.arrowUp;
  static const IconData arrowDown = LucideIcons.arrowDown;
  static const IconData arrowUpward = LucideIcons.arrowUp;
  static const IconData arrowDownward = LucideIcons.arrowDown;

  // ============ Premium / Subscription ============

  static const IconData workspacePremium = LucideIcons.crown;
  static const IconData cardMembership = LucideIcons.creditCard;
  static const IconData celebration = LucideIcons.partyPopper;
  static const IconData cardGiftcard = LucideIcons.gift;

  // ============ AI / Smart Features ============

  static const IconData autoAwesome = LucideIcons.sparkles;
  static const IconData autoFixHigh = LucideIcons.wand2;
  static const IconData psychology = LucideIcons.brain;
  static const IconData psychologyOutlined = LucideIcons.brain;
  static const IconData memory = LucideIcons.cpu;
  static const IconData taskAlt = LucideIcons.checkCircle;
  static const IconData calculate = LucideIcons.calculator;
  static const IconData calculateOutlined = LucideIcons.calculator;
  static const IconData buildOutlined = LucideIcons.wrench;

  static const IconData deepResearch = LucideIcons.searchCode;

  // ============ Web / Network ============

  static const IconData language = LucideIcons.globe;
  static const IconData travelExplore = LucideIcons.globe;
  static const IconData link = LucideIcons.link;
  static const IconData linkOff = LucideIcons.unlink;
  static const IconData wifi = LucideIcons.wifi;
  static const IconData wifiOff = LucideIcons.wifiOff;
  static const IconData router = LucideIcons.router;
  static const IconData dns = LucideIcons.server;
  static const IconData label = LucideIcons.tag;
  static const IconData infoOutlined = LucideIcons.info;

  // ============ Devices ============

  static const IconData devices = LucideIcons.monitorSmartphone;
  static const IconData smartphone = LucideIcons.smartphone;
  static const IconData phoneAndroid = LucideIcons.smartphone;
  static const IconData phoneIphone = LucideIcons.smartphone;
  static const IconData desktopWindows = LucideIcons.monitor;
  static const IconData desktopMac = LucideIcons.laptop;
  static const IconData computer = LucideIcons.monitor;
  static const IconData removeCircleOutline = LucideIcons.minusCircle;

  // ============ Communication ============

  static const IconData email = LucideIcons.mail;
  static const IconData emailOutlined = LucideIcons.mail;
  static const IconData inbox = LucideIcons.inbox;
  static const IconData inboxOutlined = LucideIcons.inbox;

  // ============ Time ============

  static const IconData schedule = LucideIcons.clock;
  static const IconData timer = LucideIcons.timer;
  static const IconData timerOutlined = LucideIcons.timer;
  static const IconData hourglass = LucideIcons.hourglass;
  static const IconData calendarToday = LucideIcons.calendar;
  static const IconData calendarMonth = LucideIcons.calendarDays;
  static const IconData calendarViewWeek = LucideIcons.calendarRange;
  static const IconData calendarViewMonth = LucideIcons.calendarDays;
  static const IconData history = LucideIcons.history;

  // ============ Data / Storage ============

  static const IconData storage = LucideIcons.database;
  static const IconData formatListNumbered = LucideIcons.listOrdered;
  static const IconData formatQuote = LucideIcons.quote;
  static const IconData layers = LucideIcons.layers;

  // ============ Miscellaneous ============

  static const IconData bugReport = LucideIcons.bug;
  static const IconData bugReportOutlined = LucideIcons.bug;
  static const IconData cleaningServices = LucideIcons.sparkle;
  static const IconData cleaningServicesOutlined = LucideIcons.sparkle;
  static const IconData autoDelete = LucideIcons.timerReset;
  static const IconData autoDeleteOutlined = LucideIcons.timerReset;
  static const IconData flag = LucideIcons.flag;
  static const IconData flagOutlined = LucideIcons.flag;
  static const IconData store = LucideIcons.store;
  static const IconData shop = LucideIcons.shoppingBag;
  static const IconData allInclusive = LucideIcons.infinity;
  static const IconData wallet = LucideIcons.wallet;
  static const IconData walletOutlined = LucideIcons.wallet;
  static const IconData backspace = LucideIcons.delete;
  static const IconData backspaceOutlined = LucideIcons.delete;
  static const IconData brush = LucideIcons.paintbrush;
  static const IconData gMobiledata = LucideIcons.gem;

  // ============ Tool Activity (Hermes tool-progress rows) ============

  static const IconData terminal = LucideIcons.terminal;
  static const IconData bookOpen = LucideIcons.bookOpen;
  // `LucideIcons.library`, not `bookOpen`: a skill lookup and a file read sit
  // on adjacent rows and must not draw the same glyph.
  static const IconData library = LucideIcons.library;
  static const IconData fileEdit = LucideIcons.fileEdit;
  static const IconData fileSearch = LucideIcons.fileSearch;
  static const IconData pointerClick = LucideIcons.mousePointerClick;

  /// Forward navigation in the agent browser (pairs with [arrowBack]).
  static const IconData arrowRightNav = LucideIcons.arrowRight;

  /// Taking manual control of the agent browser.
  static const IconData takeControl = LucideIcons.hand;
  static const IconData keyboard = LucideIcons.keyboard;
  static const IconData scrollText = LucideIcons.scrollText;
  static const IconData video = LucideIcons.video;
  static const IconData listTodo = LucideIcons.listTodo;
  static const IconData listChecks = LucideIcons.listChecks;
  static const IconData gitBranch = LucideIcons.gitBranch;
  static const IconData smile = LucideIcons.smile;
  static const IconData lightbulb = LucideIcons.lightbulb;
  static const IconData plug = LucideIcons.plug;

  // ============ Radio Buttons (used in selection UIs) ============

  static const IconData radioButtonChecked = LucideIcons.circleDot;
  static const IconData radioButtonUnchecked = LucideIcons.circle;

  // ============ File Types (see `iconForMediaFile` below) ============
  //
  // Kept as one block so the family can be read — and merged — in one place.
  // Every surface that draws a stored file resolves its glyph through
  // `iconForMediaFile`; these constants are that helper's vocabulary.

  static const IconData filePdf = LucideIcons.fileType;
  static const IconData fileArchive = LucideIcons.fileArchive;
  static const IconData fileAudio = LucideIcons.fileAudio;
  static const IconData fileVideo = LucideIcons.fileVideo;
  static const IconData fileImage = LucideIcons.fileImage;
  static const IconData fileCode = LucideIcons.fileCode;
  static const IconData fileJson = LucideIcons.fileJson;
  static const IconData fileSpreadsheet = LucideIcons.fileSpreadsheet;
  static const IconData fileDocument = LucideIcons.fileText;

  // Open Rail icon vocabulary.
  static const IconData panelLeftClose = LucideIcons.panelLeftClose;
  static const IconData panelLeftOpen = LucideIcons.panelLeftOpen;
  static const IconData sparkles = LucideIcons.sparkles;
  static const IconData egg = LucideIcons.egg;
  static const IconData cpu = LucideIcons.cpu;
  static const IconData briefcase = LucideIcons.briefcase;
  static const IconData slashSquare = LucideIcons.squareSlash;
  static const IconData command = LucideIcons.command;
  static const IconData shieldAlert = LucideIcons.shieldAlert;
  static const IconData shieldCheck = LucideIcons.shieldCheck;
  static const IconData hand = LucideIcons.hand;
  static const IconData zap = LucideIcons.zap;
  static const IconData ban = LucideIcons.ban;
  static const IconData checkCircle2 = LucideIcons.checkCircle2;
  static const IconData rotateCcw = LucideIcons.rotateCcw;
  static const IconData lockKeyhole = LucideIcons.lock;
  static const IconData deleteLeft = LucideIcons.delete;
  static const IconData compass = LucideIcons.compass;
  static const IconData server = LucideIcons.server;
  static const IconData brain = LucideIcons.brain;
  static const IconData listTree = LucideIcons.listTree;
  static const IconData layoutList = LucideIcons.layoutList;
  static const IconData wandSparkles = LucideIcons.wand2;
  static const IconData gauge = LucideIcons.gauge;
  static const IconData waves = LucideIcons.waves;
  static const IconData square = LucideIcons.square;

  // ============ Hermes source platforms (imported history) ============

  // Lucide has no brand marks; Phosphor's regular logos match its stroke.
  static const IconData telegramLogo = PhosphorIconsRegular.telegramLogo;
  static const IconData discordLogo = PhosphorIconsRegular.discordLogo;
  static const IconData slackLogo = PhosphorIconsRegular.slackLogo;
  static const IconData whatsappLogo = PhosphorIconsRegular.whatsappLogo;

  static const IconData starFilled = PhosphorIconsFill.star;

  static const IconData userX = LucideIcons.userX;

  static const IconData folderPlus = LucideIcons.folderPlus;
  static const IconData exportMarkdown = LucideIcons.fileCode;
  static const IconData exportPlainText = LucideIcons.fileType;
}

/// The glyph that stands for one stored file.
///
/// [mimeType] decides whenever it says something specific, because a sender
/// can name a PDF `report` or `report.bin` and the declared type is still the
/// truth. A generic or absent type (`application/octet-stream` and friends)
/// falls back to the extension, and an unrecognised file keeps the neutral
/// page glyph rather than guessing.
///
/// Pure: no context, no theme, no I/O — the same inputs always answer the same
/// icon, which is what makes it testable as a table.
IconData iconForMediaFile({String? mimeType, String? fileName}) =>
    _iconForMimeType(mimeType) ??
    _iconForExtension(fileName) ??
    AppIcons.insertDriveFile;

IconData? _iconForMimeType(String? mimeType) {
  if (mimeType == null) return null;
  final mime = mimeType.trim().toLowerCase();
  if (mime.isEmpty) return null;
  // Strip any `; charset=…` parameter: `text/plain; charset=utf-8` is still
  // plain text.
  final type = mime.split(';').first.trim();
  if (_archiveMimeTypes.contains(type)) return AppIcons.fileArchive;
  if (_spreadsheetMimeTypes.contains(type)) return AppIcons.fileSpreadsheet;
  if (_codeMimeTypes.contains(type)) return AppIcons.fileCode;
  return switch (type) {
    'application/pdf' => AppIcons.filePdf,
    'application/json' || 'text/json' => AppIcons.fileJson,
    'text/plain' ||
    'text/markdown' ||
    'text/x-markdown' => AppIcons.fileDocument,
    _ when type.startsWith('audio/') => AppIcons.fileAudio,
    _ when type.startsWith('video/') => AppIcons.fileVideo,
    _ when type.startsWith('image/') => AppIcons.fileImage,
    // Anything else textual is source-ish: HTML, XML, CSS, shell.
    _ when type.startsWith('text/') => AppIcons.fileCode,
    _ => null,
  };
}

IconData? _iconForExtension(String? fileName) {
  if (fileName == null) return null;
  final dot = fileName.lastIndexOf('.');
  if (dot <= 0 || dot == fileName.length - 1) return null;
  final extension = fileName.substring(dot + 1).toLowerCase();
  if (_archiveExtensions.contains(extension)) return AppIcons.fileArchive;
  if (_audioExtensions.contains(extension)) return AppIcons.fileAudio;
  if (_videoExtensions.contains(extension)) return AppIcons.fileVideo;
  if (_imageExtensions.contains(extension)) return AppIcons.fileImage;
  if (_spreadsheetExtensions.contains(extension)) {
    return AppIcons.fileSpreadsheet;
  }
  if (_documentExtensions.contains(extension)) return AppIcons.fileDocument;
  if (_codeExtensions.contains(extension)) return AppIcons.fileCode;
  return switch (extension) {
    'pdf' => AppIcons.filePdf,
    'json' => AppIcons.fileJson,
    _ => null,
  };
}

const _archiveMimeTypes = <String>{
  'application/zip',
  'application/x-zip-compressed',
  'application/x-7z-compressed',
  'application/vnd.rar',
  'application/x-rar-compressed',
  'application/x-tar',
  'application/gzip',
  'application/x-gzip',
  'application/x-bzip2',
  'application/x-xz',
};

const _spreadsheetMimeTypes = <String>{
  'text/csv',
  'text/tab-separated-values',
  'application/vnd.ms-excel',
  'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  'application/vnd.oasis.opendocument.spreadsheet',
};

const _codeMimeTypes = <String>{
  'application/javascript',
  'application/x-sh',
  'application/xml',
  'application/x-yaml',
  'application/toml',
};

const _archiveExtensions = <String>{
  'zip',
  '7z',
  'rar',
  'tar',
  'gz',
  'tgz',
  'bz2',
  'xz',
};

const _audioExtensions = <String>{
  'wav',
  'mp3',
  'm4a',
  'aac',
  'ogg',
  'oga',
  'opus',
  'flac',
  'weba',
};

const _videoExtensions = <String>{
  'mp4',
  'm4v',
  'mov',
  'mkv',
  'webm',
  'avi',
  '3gp',
};

const _imageExtensions = <String>{
  'png',
  'jpg',
  'jpeg',
  'gif',
  'webp',
  'bmp',
  'heic',
  'heif',
  'svg',
  'avif',
};

const _spreadsheetExtensions = <String>{'csv', 'tsv', 'xls', 'xlsx', 'ods'};

const _documentExtensions = <String>{
  'txt',
  'md',
  'markdown',
  'rtf',
  'log',
  'doc',
  'docx',
  'odt',
};

const _codeExtensions = <String>{
  'dart',
  'js',
  'mjs',
  'ts',
  'tsx',
  'jsx',
  'py',
  'java',
  'kt',
  'kts',
  'swift',
  'c',
  'h',
  'cpp',
  'cc',
  'hpp',
  'cs',
  'go',
  'rs',
  'rb',
  'php',
  'sh',
  'bash',
  'ps1',
  'html',
  'htm',
  'css',
  'scss',
  'xml',
  'yaml',
  'yml',
  'toml',
  'ini',
  'sql',
};
