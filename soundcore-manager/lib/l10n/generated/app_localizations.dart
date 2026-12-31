// ignore_for_file: deprecated_member_use
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:intl/intl.dart' as intl;

import 'app_localizations_en.dart';
import 'app_localizations_zh.dart';

// ignore_for_file: type=lint

/// Callers can lookup localized strings with an instance of AppLocalizations
/// returned by `AppLocalizations.of(context)`.
///
/// Applications need to include `AppLocalizations.delegate()` in their app's
/// `localizationDelegates` list, and the locales they support in the app's
/// `supportedLocales` list. For example:
///
/// ```dart
/// import 'generated/app_localizations.dart';
///
/// return MaterialApp(
///   localizationsDelegates: AppLocalizations.localizationsDelegates,
///   supportedLocales: AppLocalizations.supportedLocales,
///   home: MyApplicationHome(),
/// );
/// ```
///
/// ## Update pubspec.yaml
///
/// Please make sure to update your pubspec.yaml to include the following
/// packages:
///
/// ```yaml
/// dependencies:
///   # Internationalization support.
///   flutter_localizations:
///     sdk: flutter
///   intl: any # Use the pinned version from flutter_localizations
///
///   # Rest of dependencies
/// ```
///
/// ## iOS Applications
///
/// iOS applications define key application metadata, including supported
/// locales, in an Info.plist file that is built into the application bundle.
/// To configure the locales supported by your app, you’ll need to edit this
/// file.
///
/// First, open your project’s ios/Runner.xcworkspace Xcode workspace file.
/// Then, in the Project Navigator, open the Info.plist file under the Runner
/// project’s Runner folder.
///
/// Next, select the Information Property List item, select Add Item from the
/// Editor menu, then select Localizations from the pop-up menu.
///
/// Select and expand the newly-created Localizations item then, for each
/// locale your application supports, add a new item and select the locale
/// you wish to add from the pop-up menu in the Value field. This list should
/// be consistent with the languages listed in the AppLocalizations.supportedLocales
/// property.
abstract class AppLocalizations {
  AppLocalizations(String locale)
    : localeName = intl.Intl.canonicalizedLocale(locale.toString());

  final String localeName;

  static AppLocalizations? of(BuildContext context) {
    return Localizations.of<AppLocalizations>(context, AppLocalizations);
  }

  static const LocalizationsDelegate<AppLocalizations> delegate =
      _AppLocalizationsDelegate();

  /// A list of this localizations delegate along with the default localizations
  /// delegates.
  ///
  /// Returns a list of localizations delegates containing this delegate along with
  /// GlobalMaterialLocalizations.delegate, GlobalCupertinoLocalizations.delegate,
  /// and GlobalWidgetsLocalizations.delegate.
  ///
  /// Additional delegates can be added by appending to this list in
  /// MaterialApp. This list does not have to be used at all if a custom list
  /// of delegates is preferred or required.
  static const List<LocalizationsDelegate<dynamic>> localizationsDelegates =
      <LocalizationsDelegate<dynamic>>[
        delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
      ];

  /// A list of this localizations delegate's supported locales.
  static const List<Locale> supportedLocales = <Locale>[
    Locale('en'),
    Locale('zh'),
  ];

  /// No description provided for @settingsLanguageTitle.
  ///
  /// In zh, this message translates to:
  /// **'语言 / Language'**
  String get settingsLanguageTitle;

  /// No description provided for @settingsLanguageSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'「跟随系统」使用 macOS 的首选语言。'**
  String get settingsLanguageSubtitle;

  /// No description provided for @settingsLanguageSystem.
  ///
  /// In zh, this message translates to:
  /// **'跟随系统'**
  String get settingsLanguageSystem;

  /// No description provided for @settingsLanguageZh.
  ///
  /// In zh, this message translates to:
  /// **'简体中文'**
  String get settingsLanguageZh;

  /// No description provided for @settingsLanguageEn.
  ///
  /// In zh, this message translates to:
  /// **'English'**
  String get settingsLanguageEn;

  /// No description provided for @statusAppExiting.
  ///
  /// In zh, this message translates to:
  /// **'App 正在退出'**
  String get statusAppExiting;

  /// No description provided for @errorSaveFailed.
  ///
  /// In zh, this message translates to:
  /// **'保存失败：{error}'**
  String errorSaveFailed(String error);

  /// No description provided for @commonCancel.
  ///
  /// In zh, this message translates to:
  /// **'取消'**
  String get commonCancel;

  /// No description provided for @menuStateConnecting.
  ///
  /// In zh, this message translates to:
  /// **'正在连接…'**
  String get menuStateConnecting;

  /// No description provided for @menuStateTakeUnknown.
  ///
  /// In zh, this message translates to:
  /// **'录音状态待确认'**
  String get menuStateTakeUnknown;

  /// No description provided for @menuStateDisconnected.
  ///
  /// In zh, this message translates to:
  /// **'未连接'**
  String get menuStateDisconnected;

  /// No description provided for @menuStateConnected.
  ///
  /// In zh, this message translates to:
  /// **'已连接'**
  String get menuStateConnected;

  /// No description provided for @menuBusyPleaseWait.
  ///
  /// In zh, this message translates to:
  /// **'请稍候'**
  String get menuBusyPleaseWait;

  /// No description provided for @menuStartRecording.
  ///
  /// In zh, this message translates to:
  /// **'开始录音'**
  String get menuStartRecording;

  /// No description provided for @menuPauseRecording.
  ///
  /// In zh, this message translates to:
  /// **'暂停录音'**
  String get menuPauseRecording;

  /// No description provided for @menuResumeRecording.
  ///
  /// In zh, this message translates to:
  /// **'继续录音'**
  String get menuResumeRecording;

  /// No description provided for @menuStopRecording.
  ///
  /// In zh, this message translates to:
  /// **'结束录音'**
  String get menuStopRecording;

  /// No description provided for @menuCancelQueuedStart.
  ///
  /// In zh, this message translates to:
  /// **'取消自动开始'**
  String get menuCancelQueuedStart;

  /// No description provided for @menuDisconnectDevice.
  ///
  /// In zh, this message translates to:
  /// **'断开连接'**
  String get menuDisconnectDevice;

  /// No description provided for @menuBindDevice.
  ///
  /// In zh, this message translates to:
  /// **'绑定设备'**
  String get menuBindDevice;

  /// No description provided for @menuUnbindDevice.
  ///
  /// In zh, this message translates to:
  /// **'解绑设备…'**
  String get menuUnbindDevice;

  /// No description provided for @menuConnectDevice.
  ///
  /// In zh, this message translates to:
  /// **'连接设备'**
  String get menuConnectDevice;

  /// No description provided for @menuConnectMenuTitle.
  ///
  /// In zh, this message translates to:
  /// **'连接'**
  String get menuConnectMenuTitle;

  /// No description provided for @menuConnectNamed.
  ///
  /// In zh, this message translates to:
  /// **'连接 {name}'**
  String menuConnectNamed(String name);

  /// No description provided for @menuBoundSuffix.
  ///
  /// In zh, this message translates to:
  /// **'{name} 已绑定'**
  String menuBoundSuffix(String name);

  /// No description provided for @menuScanNearby.
  ///
  /// In zh, this message translates to:
  /// **'扫描附近设备'**
  String get menuScanNearby;

  /// No description provided for @menuStopScan.
  ///
  /// In zh, this message translates to:
  /// **'停止扫描'**
  String get menuStopScan;

  /// No description provided for @menuShowMainWindow.
  ///
  /// In zh, this message translates to:
  /// **'显示主窗口'**
  String get menuShowMainWindow;

  /// No description provided for @menuOpenWorkbench.
  ///
  /// In zh, this message translates to:
  /// **'打开工作台'**
  String get menuOpenWorkbench;

  /// No description provided for @menuMore.
  ///
  /// In zh, this message translates to:
  /// **'更多…'**
  String get menuMore;

  /// No description provided for @menuQuitApp.
  ///
  /// In zh, this message translates to:
  /// **'退出 D3200 Bridge'**
  String get menuQuitApp;

  /// No description provided for @menuAudioProfileMenuTitle.
  ///
  /// In zh, this message translates to:
  /// **'声场模式'**
  String get menuAudioProfileMenuTitle;

  /// No description provided for @menuSoundFieldLabel.
  ///
  /// In zh, this message translates to:
  /// **'声场'**
  String get menuSoundFieldLabel;

  /// No description provided for @menuProfileFar.
  ///
  /// In zh, this message translates to:
  /// **'远端'**
  String get menuProfileFar;

  /// No description provided for @menuProfileShirt.
  ///
  /// In zh, this message translates to:
  /// **'衣领'**
  String get menuProfileShirt;

  /// No description provided for @menuProfileClose.
  ///
  /// In zh, this message translates to:
  /// **'贴嘴'**
  String get menuProfileClose;

  /// No description provided for @menuProfileOff.
  ///
  /// In zh, this message translates to:
  /// **'原声'**
  String get menuProfileOff;

  /// No description provided for @menuStateRowPrefix.
  ///
  /// In zh, this message translates to:
  /// **'状态：{value}'**
  String menuStateRowPrefix(String value);

  /// No description provided for @menuDeviceRowPrefix.
  ///
  /// In zh, this message translates to:
  /// **'设备：{value}'**
  String menuDeviceRowPrefix(String value);

  /// No description provided for @menuMicBatteryPrefix.
  ///
  /// In zh, this message translates to:
  /// **'麦克风电量：{value}'**
  String menuMicBatteryPrefix(String value);

  /// No description provided for @menuBoxBatteryPrefix.
  ///
  /// In zh, this message translates to:
  /// **'充电盒电量：{value}'**
  String menuBoxBatteryPrefix(String value);

  /// No description provided for @menuMicBatteryTooltip.
  ///
  /// In zh, this message translates to:
  /// **'麦克风电量 {value}'**
  String menuMicBatteryTooltip(String value);

  /// No description provided for @menuBoxBatteryTooltip.
  ///
  /// In zh, this message translates to:
  /// **'充电盒电量 {value}'**
  String menuBoxBatteryTooltip(String value);

  /// No description provided for @menuMicBatteryShort.
  ///
  /// In zh, this message translates to:
  /// **'麦克风 {value}'**
  String menuMicBatteryShort(String value);

  /// No description provided for @menuBoxBatteryShort.
  ///
  /// In zh, this message translates to:
  /// **'充电盒 {value}'**
  String menuBoxBatteryShort(String value);

  /// No description provided for @menuBatteryReading.
  ///
  /// In zh, this message translates to:
  /// **'读取中…'**
  String get menuBatteryReading;

  /// No description provided for @menuBatteryChargingSuffix.
  ///
  /// In zh, this message translates to:
  /// **'（充电中）'**
  String get menuBatteryChargingSuffix;

  /// No description provided for @menuBatteryChargingShort.
  ///
  /// In zh, this message translates to:
  /// **' 充电中'**
  String get menuBatteryChargingShort;

  /// No description provided for @menuSetDefaultInput.
  ///
  /// In zh, this message translates to:
  /// **'设为默认输入'**
  String get menuSetDefaultInput;

  /// No description provided for @menuDefaultInput.
  ///
  /// In zh, this message translates to:
  /// **'默认输入'**
  String get menuDefaultInput;

  /// No description provided for @menuDefaultInputIsDefault.
  ///
  /// In zh, this message translates to:
  /// **'已设为默认'**
  String get menuDefaultInputIsDefault;

  /// No description provided for @menuDefaultInputNotDefault.
  ///
  /// In zh, this message translates to:
  /// **'非默认'**
  String get menuDefaultInputNotDefault;

  /// No description provided for @menuDefaultInputUnknown.
  ///
  /// In zh, this message translates to:
  /// **'未知'**
  String get menuDefaultInputUnknown;

  /// No description provided for @menuRowUnavailableSuffix.
  ///
  /// In zh, this message translates to:
  /// **'（当前不可用）'**
  String get menuRowUnavailableSuffix;

  /// No description provided for @menuRecentAlerts.
  ///
  /// In zh, this message translates to:
  /// **'最近提醒'**
  String get menuRecentAlerts;

  /// No description provided for @menuBadgeUnread.
  ///
  /// In zh, this message translates to:
  /// **'有未读提醒'**
  String get menuBadgeUnread;

  /// No description provided for @menuAxDevice.
  ///
  /// In zh, this message translates to:
  /// **'设备 {name}'**
  String menuAxDevice(String name);

  /// No description provided for @menuAxListSeparator.
  ///
  /// In zh, this message translates to:
  /// **'，'**
  String get menuAxListSeparator;

  /// No description provided for @menuAxError.
  ///
  /// In zh, this message translates to:
  /// **'错误：{text}，打开工作台查看'**
  String menuAxError(String text);

  /// No description provided for @menuUnbindTitle.
  ///
  /// In zh, this message translates to:
  /// **'确认解绑？'**
  String get menuUnbindTitle;

  /// No description provided for @menuUnbindBody1.
  ///
  /// In zh, this message translates to:
  /// **'解绑命令与飞书相同，payload 00。'**
  String get menuUnbindBody1;

  /// No description provided for @menuUnbindBody2.
  ///
  /// In zh, this message translates to:
  /// **'解绑不会清空录音或恢复出厂。'**
  String get menuUnbindBody2;

  /// No description provided for @menuUnbindBody3.
  ///
  /// In zh, this message translates to:
  /// **'成功后会断开连接。'**
  String get menuUnbindBody3;

  /// No description provided for @menuUnbindBody4.
  ///
  /// In zh, this message translates to:
  /// **'解绑只移除本机的绑定记录，设备上的录音仍会保留。'**
  String get menuUnbindBody4;

  /// No description provided for @menuUnbind.
  ///
  /// In zh, this message translates to:
  /// **'解绑'**
  String get menuUnbind;

  /// No description provided for @loginItemRequiresApproval.
  ///
  /// In zh, this message translates to:
  /// **'已注册，等待系统允许。请在「系统设置 → 通用 → 登录项」中允许本 App。'**
  String get loginItemRequiresApproval;

  /// No description provided for @loginItemNotInApplications.
  ///
  /// In zh, this message translates to:
  /// **'请先把 App 移到「应用程序」文件夹，再开启登录时自动启动。'**
  String get loginItemNotInApplications;

  /// No description provided for @loginItemInvalidSignature.
  ///
  /// In zh, this message translates to:
  /// **'当前构建为 ad-hoc 签名，系统拒绝注册登录项。请在「系统设置 → 通用 → 登录项」中手动添加本 App。'**
  String get loginItemInvalidSignature;

  /// No description provided for @loginItemOperationFailed.
  ///
  /// In zh, this message translates to:
  /// **'登录项操作失败：{error}'**
  String loginItemOperationFailed(String error);

  /// No description provided for @loginItemUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'当前环境不支持自动设置登录项。'**
  String get loginItemUnavailable;

  /// No description provided for @loginItemOnlyOnMacos.
  ///
  /// In zh, this message translates to:
  /// **'登录项仅在 macOS 可用。'**
  String get loginItemOnlyOnMacos;

  /// No description provided for @loginItemChannelUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'当前构建未提供登录项控制；请在「系统设置 → 通用 → 登录项」中手动添加本 App。'**
  String get loginItemChannelUnavailable;

  /// No description provided for @loginItemStatusUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'登录项状态不可用。'**
  String get loginItemStatusUnavailable;

  /// No description provided for @loginItemPlatformErrorWithMessage.
  ///
  /// In zh, this message translates to:
  /// **'{message}（{code}）'**
  String loginItemPlatformErrorWithMessage(String message, String code);

  /// No description provided for @loginItemPlatformError.
  ///
  /// In zh, this message translates to:
  /// **'登录项操作失败（{code}）'**
  String loginItemPlatformError(String code);

  /// No description provided for @loginItemPlatformErrorGeneric.
  ///
  /// In zh, this message translates to:
  /// **'登录项操作失败'**
  String get loginItemPlatformErrorGeneric;

  /// No description provided for @statusPreparingDevice.
  ///
  /// In zh, this message translates to:
  /// **'正在准备设备…'**
  String get statusPreparingDevice;

  /// No description provided for @statusPlaying.
  ///
  /// In zh, this message translates to:
  /// **'正在播放'**
  String get statusPlaying;

  /// No description provided for @statusPlayingAt.
  ///
  /// In zh, this message translates to:
  /// **'正在播放 · {sec}s'**
  String statusPlayingAt(String sec);

  /// No description provided for @statusPreparingPlayback.
  ///
  /// In zh, this message translates to:
  /// **'正在准备播放…'**
  String get statusPreparingPlayback;

  /// No description provided for @statusListingFiles.
  ///
  /// In zh, this message translates to:
  /// **'正在获取录音列表…'**
  String get statusListingFiles;

  /// No description provided for @statusRecording.
  ///
  /// In zh, this message translates to:
  /// **'录音中'**
  String get statusRecording;

  /// No description provided for @statusRecordingFile.
  ///
  /// In zh, this message translates to:
  /// **'录音中 · 文件 {fileId}'**
  String statusRecordingFile(int fileId);

  /// No description provided for @statusSaved.
  ///
  /// In zh, this message translates to:
  /// **'已保存'**
  String get statusSaved;

  /// No description provided for @statusExportCancelled.
  ///
  /// In zh, this message translates to:
  /// **'已取消导出'**
  String get statusExportCancelled;

  /// No description provided for @errorExportWavFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法导出 WAV，请重试'**
  String get errorExportWavFailed;

  /// No description provided for @errorPreparePlaybackFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法准备播放，录音已保留，请重试'**
  String get errorPreparePlaybackFailed;

  /// No description provided for @errorDeviceNoResponse.
  ///
  /// In zh, this message translates to:
  /// **'设备无响应，请重新连接'**
  String get errorDeviceNoResponse;

  /// No description provided for @errorDeviceSerialMismatch.
  ///
  /// In zh, this message translates to:
  /// **'设备序列号与本机保存的记录不一致，已断开连接。请确认是本机录音豆后重试。'**
  String get errorDeviceSerialMismatch;

  /// No description provided for @transcriptDefaultSpeaker.
  ///
  /// In zh, this message translates to:
  /// **'说话人 {id}'**
  String transcriptDefaultSpeaker(String id);

  /// No description provided for @statusStartingRecording.
  ///
  /// In zh, this message translates to:
  /// **'正在开始录音…'**
  String get statusStartingRecording;

  /// No description provided for @statusGettingDeviceInfo.
  ///
  /// In zh, this message translates to:
  /// **'正在获取设备信息…'**
  String get statusGettingDeviceInfo;

  /// No description provided for @statusSyncingClock.
  ///
  /// In zh, this message translates to:
  /// **'正在同步时钟…'**
  String get statusSyncingClock;

  /// No description provided for @statusPausingRecording.
  ///
  /// In zh, this message translates to:
  /// **'正在暂停录音…'**
  String get statusPausingRecording;

  /// No description provided for @statusResumingRecording.
  ///
  /// In zh, this message translates to:
  /// **'正在继续录音…'**
  String get statusResumingRecording;

  /// No description provided for @statusStoppingRecording.
  ///
  /// In zh, this message translates to:
  /// **'正在结束录音…'**
  String get statusStoppingRecording;

  /// No description provided for @statusBinding.
  ///
  /// In zh, this message translates to:
  /// **'正在绑定…'**
  String get statusBinding;

  /// No description provided for @statusUnbinding.
  ///
  /// In zh, this message translates to:
  /// **'正在解绑…'**
  String get statusUnbinding;

  /// No description provided for @statusFactoryReset.
  ///
  /// In zh, this message translates to:
  /// **'正在恢复出厂…'**
  String get statusFactoryReset;

  /// No description provided for @statusEnablingFindMy.
  ///
  /// In zh, this message translates to:
  /// **'正在开启查找…'**
  String get statusEnablingFindMy;

  /// No description provided for @statusDisablingFindMy.
  ///
  /// In zh, this message translates to:
  /// **'正在关闭查找…'**
  String get statusDisablingFindMy;

  /// No description provided for @statusLoginItemEnabled.
  ///
  /// In zh, this message translates to:
  /// **'已开启登录时自动启动'**
  String get statusLoginItemEnabled;

  /// No description provided for @statusLoginItemDisabled.
  ///
  /// In zh, this message translates to:
  /// **'已关闭登录时自动启动'**
  String get statusLoginItemDisabled;

  /// No description provided for @errorLoginItemBusy.
  ///
  /// In zh, this message translates to:
  /// **'正在处理登录项状态，请稍候'**
  String get errorLoginItemBusy;

  /// No description provided for @errorLoginItemStatusUnread.
  ///
  /// In zh, this message translates to:
  /// **'尚未读取登录项状态，请稍后重试'**
  String get errorLoginItemStatusUnread;

  /// No description provided for @errorLoginItemUnsupported.
  ///
  /// In zh, this message translates to:
  /// **'当前环境不支持自动设置登录项'**
  String get errorLoginItemUnsupported;

  /// No description provided for @errorLoginItemStatusError.
  ///
  /// In zh, this message translates to:
  /// **'登录项状态异常，请重试'**
  String get errorLoginItemStatusError;

  /// No description provided for @errorLoginItemSetFailed.
  ///
  /// In zh, this message translates to:
  /// **'登录项设置失败'**
  String get errorLoginItemSetFailed;

  /// No description provided for @errorLoginItemNotEffective.
  ///
  /// In zh, this message translates to:
  /// **'登录项未生效；请在「系统设置 → 通用 → 登录项」中允许本 App。'**
  String get errorLoginItemNotEffective;

  /// No description provided for @errorLoginItemStillEnabled.
  ///
  /// In zh, this message translates to:
  /// **'登录项仍处于开启状态；请在「系统设置 → 通用 → 登录项」中关闭。'**
  String get errorLoginItemStillEnabled;

  /// No description provided for @errorLoginItemReadFailed.
  ///
  /// In zh, this message translates to:
  /// **'读取登录项状态失败：{error}'**
  String errorLoginItemReadFailed(String error);

  /// No description provided for @commonClose.
  ///
  /// In zh, this message translates to:
  /// **'关闭'**
  String get commonClose;

  /// No description provided for @commonDetails.
  ///
  /// In zh, this message translates to:
  /// **'详情'**
  String get commonDetails;

  /// No description provided for @commonResume.
  ///
  /// In zh, this message translates to:
  /// **'继续'**
  String get commonResume;

  /// No description provided for @commonPaused.
  ///
  /// In zh, this message translates to:
  /// **'已暂停'**
  String get commonPaused;

  /// No description provided for @commonSaving.
  ///
  /// In zh, this message translates to:
  /// **'正在保存'**
  String get commonSaving;

  /// No description provided for @commonScan.
  ///
  /// In zh, this message translates to:
  /// **'扫描'**
  String get commonScan;

  /// No description provided for @commonScanning.
  ///
  /// In zh, this message translates to:
  /// **'正在扫描'**
  String get commonScanning;

  /// No description provided for @commonConnecting.
  ///
  /// In zh, this message translates to:
  /// **'正在连接'**
  String get commonConnecting;

  /// No description provided for @commonLastConnected.
  ///
  /// In zh, this message translates to:
  /// **'上次连接'**
  String get commonLastConnected;

  /// No description provided for @commonNoDeviceConnected.
  ///
  /// In zh, this message translates to:
  /// **'未连接设备'**
  String get commonNoDeviceConnected;

  /// No description provided for @commonRecordingTitle.
  ///
  /// In zh, this message translates to:
  /// **'录音'**
  String get commonRecordingTitle;

  /// No description provided for @commonBattery.
  ///
  /// In zh, this message translates to:
  /// **'电量'**
  String get commonBattery;

  /// No description provided for @commonBatteryUnknown.
  ///
  /// In zh, this message translates to:
  /// **'电量未知'**
  String get commonBatteryUnknown;

  /// No description provided for @commonCharging.
  ///
  /// In zh, this message translates to:
  /// **'充电中'**
  String get commonCharging;

  /// No description provided for @commonBatteryChargingLabel.
  ///
  /// In zh, this message translates to:
  /// **'{percent}，充电中'**
  String commonBatteryChargingLabel(String percent);

  /// No description provided for @commonPausePlayback.
  ///
  /// In zh, this message translates to:
  /// **'暂停播放'**
  String get commonPausePlayback;

  /// No description provided for @commonResumePlayback.
  ///
  /// In zh, this message translates to:
  /// **'继续播放'**
  String get commonResumePlayback;

  /// No description provided for @navHome.
  ///
  /// In zh, this message translates to:
  /// **'首页'**
  String get navHome;

  /// No description provided for @navDevice.
  ///
  /// In zh, this message translates to:
  /// **'设备'**
  String get navDevice;

  /// No description provided for @navSettings.
  ///
  /// In zh, this message translates to:
  /// **'设置'**
  String get navSettings;

  /// No description provided for @navBrand.
  ///
  /// In zh, this message translates to:
  /// **'录音豆'**
  String get navBrand;

  /// No description provided for @shellClosePlayer.
  ///
  /// In zh, this message translates to:
  /// **'关闭播放器'**
  String get shellClosePlayer;

  /// No description provided for @homeWorkbenchTitle.
  ///
  /// In zh, this message translates to:
  /// **'录音库'**
  String get homeWorkbenchTitle;

  /// No description provided for @homeAutoDeleteNoticeTitle.
  ///
  /// In zh, this message translates to:
  /// **'用完自动清理设备录音（已开启）'**
  String get homeAutoDeleteNoticeTitle;

  /// No description provided for @homeAutoDeleteNoticeSummary.
  ///
  /// In zh, this message translates to:
  /// **'仅 App 开始并正常结束、本地副本完整时删除；其余保留。'**
  String get homeAutoDeleteNoticeSummary;

  /// No description provided for @homeAutoDeleteNoticeMessage.
  ///
  /// In zh, this message translates to:
  /// **'这是已有设置，不是本次更新新增的删除行为。仅当本次录音由本 App 开始并正常结束、且 Mac 本地副本完整校验通过时，才会删除设备内的这份录音。\n设备按键开始的录音、暂停过或断连过的录音一律保留；Mac 副本和文字稿始终保留。\n可在「设置 → 录音存储与保留」关闭该功能；关闭这张卡片后不再提示。'**
  String get homeAutoDeleteNoticeMessage;

  /// No description provided for @homeNotificationBannerSemantics.
  ///
  /// In zh, this message translates to:
  /// **'{title}。{body}。{time}'**
  String homeNotificationBannerSemantics(
    String title,
    String body,
    String time,
  );

  /// No description provided for @homeNotificationCloseTooltip.
  ///
  /// In zh, this message translates to:
  /// **'关闭提醒'**
  String get homeNotificationCloseTooltip;

  /// No description provided for @homeRecordingElapsedOpen.
  ///
  /// In zh, this message translates to:
  /// **'录音中 {elapsed} · 打开'**
  String homeRecordingElapsedOpen(String elapsed);

  /// No description provided for @homeScanningNearby.
  ///
  /// In zh, this message translates to:
  /// **'正在扫描附近设备…'**
  String get homeScanningNearby;

  /// No description provided for @homeScanToFindDevice.
  ///
  /// In zh, this message translates to:
  /// **'点「扫描」查找 soundcore Work'**
  String get homeScanToFindDevice;

  /// No description provided for @homeAutoStartCancelled.
  ///
  /// In zh, this message translates to:
  /// **'已取消自动开始'**
  String get homeAutoStartCancelled;

  /// No description provided for @homeQueuedStartPending.
  ///
  /// In zh, this message translates to:
  /// **'正在保存上一段，将自动开始'**
  String get homeQueuedStartPending;

  /// No description provided for @homeBridgeNoticeFallback.
  ///
  /// In zh, this message translates to:
  /// **'查看桥接日志后重试'**
  String get homeBridgeNoticeFallback;

  /// No description provided for @homeDefaultInputHint.
  ///
  /// In zh, this message translates to:
  /// **'Typeless 设为 Auto-detect 时会跟随系统默认输入。'**
  String get homeDefaultInputHint;

  /// No description provided for @homeDefaultInputHintCurrent.
  ///
  /// In zh, this message translates to:
  /// **'当前：{name}。Typeless 设为 Auto-detect 时会跟随系统默认输入。'**
  String homeDefaultInputHintCurrent(String name);

  /// No description provided for @homeDefaultInputNoticeTitle.
  ///
  /// In zh, this message translates to:
  /// **'系统默认输入不是 soundcore Work'**
  String get homeDefaultInputNoticeTitle;

  /// No description provided for @homeDetailEmptyTitle.
  ///
  /// In zh, this message translates to:
  /// **'暂无可预览的录音'**
  String get homeDetailEmptyTitle;

  /// No description provided for @homeDetailEmptyBody.
  ///
  /// In zh, this message translates to:
  /// **'用「开始录音」录制，或在「设备端」下载后，会在这里预览。'**
  String get homeDetailEmptyBody;

  /// No description provided for @homePaneHandleLabel.
  ///
  /// In zh, this message translates to:
  /// **'调整录音库宽度'**
  String get homePaneHandleLabel;

  /// No description provided for @homePaneHandleHint.
  ///
  /// In zh, this message translates to:
  /// **'左右拖动或用方向键微调'**
  String get homePaneHandleHint;

  /// No description provided for @homePaneHandleTooltip.
  ///
  /// In zh, this message translates to:
  /// **'拖动调整录音库宽度，方向键左右微调'**
  String get homePaneHandleTooltip;

  /// No description provided for @recordingTranscriptTitle.
  ///
  /// In zh, this message translates to:
  /// **'文字稿'**
  String get recordingTranscriptTitle;

  /// No description provided for @recordingSavingTake.
  ///
  /// In zh, this message translates to:
  /// **'正在保存录音'**
  String get recordingSavingTake;

  /// No description provided for @recordingBarLiveOpen.
  ///
  /// In zh, this message translates to:
  /// **'录音中 · 打开'**
  String get recordingBarLiveOpen;

  /// No description provided for @recordingBarPausedOpen.
  ///
  /// In zh, this message translates to:
  /// **'录音已暂停 · 打开'**
  String get recordingBarPausedOpen;

  /// No description provided for @recordingBarUnknownOpen.
  ///
  /// In zh, this message translates to:
  /// **'录音状态待确认 · 打开'**
  String get recordingBarUnknownOpen;

  /// No description provided for @recordingBarSavingOpen.
  ///
  /// In zh, this message translates to:
  /// **'正在保存 · 打开'**
  String get recordingBarSavingOpen;

  /// No description provided for @recordingBarOpen.
  ///
  /// In zh, this message translates to:
  /// **'打开录音'**
  String get recordingBarOpen;

  /// No description provided for @recordingRowNotDecrypted.
  ///
  /// In zh, this message translates to:
  /// **'加密未解密，不可播放'**
  String get recordingRowNotDecrypted;

  /// No description provided for @recordingRowHasTranscript.
  ///
  /// In zh, this message translates to:
  /// **'有文字稿'**
  String get recordingRowHasTranscript;

  /// No description provided for @recordingDeviceDeletePendingConfirmed.
  ///
  /// In zh, this message translates to:
  /// **'本地实时副本已收全 · 设备文件待删除'**
  String get recordingDeviceDeletePendingConfirmed;

  /// No description provided for @recordingDeviceDeletePending.
  ///
  /// In zh, this message translates to:
  /// **'设备文件待删除'**
  String get recordingDeviceDeletePending;

  /// No description provided for @recordingDeviceDeleteDeletedConfirmed.
  ///
  /// In zh, this message translates to:
  /// **'本地副本已确认 · 设备文件已删除'**
  String get recordingDeviceDeleteDeletedConfirmed;

  /// No description provided for @recordingDeviceDeleteDeleted.
  ///
  /// In zh, this message translates to:
  /// **'设备文件已删除'**
  String get recordingDeviceDeleteDeleted;

  /// No description provided for @recordingDeviceDeleteUnknown.
  ///
  /// In zh, this message translates to:
  /// **'删除状态未知 · 设备录音可能仍在'**
  String get recordingDeviceDeleteUnknown;

  /// No description provided for @recordingDeviceDeleteKeptLocalIncomplete.
  ///
  /// In zh, this message translates to:
  /// **'本地副本未确认 · 设备录音已保留'**
  String get recordingDeviceDeleteKeptLocalIncomplete;

  /// No description provided for @recordingDeviceDeleteKeptManifestMismatch.
  ///
  /// In zh, this message translates to:
  /// **'本地副本已确认 · 设备文件与本地不一致，已保留'**
  String get recordingDeviceDeleteKeptManifestMismatch;

  /// No description provided for @recordingDeviceDeleteKeptManifestStale.
  ///
  /// In zh, this message translates to:
  /// **'设备文件在结束录音后发生变化 · 已保留'**
  String get recordingDeviceDeleteKeptManifestStale;

  /// No description provided for @recordingDeviceDeleteKeptPausedTake.
  ///
  /// In zh, this message translates to:
  /// **'本次录音包含暂停 · 设备录音已保留'**
  String get recordingDeviceDeleteKeptPausedTake;

  /// No description provided for @recordingDeviceDeleteKeptInterruptedTake.
  ///
  /// In zh, this message translates to:
  /// **'录音过程中连接中断 · 设备录音已保留'**
  String get recordingDeviceDeleteKeptInterruptedTake;

  /// No description provided for @recordingDeviceDeleteKeptDeviceKeyTake.
  ///
  /// In zh, this message translates to:
  /// **'不是由 App 结束的录音 · 设备录音已保留'**
  String get recordingDeviceDeleteKeptDeviceKeyTake;

  /// No description provided for @recordingDeviceDeleteKeptAutoDeleteDisabled.
  ///
  /// In zh, this message translates to:
  /// **'未开启自动清理 · 设备录音已保留'**
  String get recordingDeviceDeleteKeptAutoDeleteDisabled;

  /// No description provided for @recordingDeviceDeleteKeptAckRejected.
  ///
  /// In zh, this message translates to:
  /// **'设备拒绝了删除请求 · 设备录音已保留'**
  String get recordingDeviceDeleteKeptAckRejected;

  /// No description provided for @recordingDeviceDeleteKeptStillPresent.
  ///
  /// In zh, this message translates to:
  /// **'设备上仍有该录音 · 可重试删除'**
  String get recordingDeviceDeleteKeptStillPresent;

  /// No description provided for @recordingDeviceDeleteKeptSupersededByNewTake.
  ///
  /// In zh, this message translates to:
  /// **'已开始新录音 · 上一条设备录音已保留'**
  String get recordingDeviceDeleteKeptSupersededByNewTake;

  /// No description provided for @recordingDeviceDeleteKeptFileIdReused.
  ///
  /// In zh, this message translates to:
  /// **'设备文件编号已变化 · 设备录音已保留'**
  String get recordingDeviceDeleteKeptFileIdReused;

  /// No description provided for @recordingDeviceDeleteKeptLocalConfirmed.
  ///
  /// In zh, this message translates to:
  /// **'本地副本已确认 · 设备录音已保留'**
  String get recordingDeviceDeleteKeptLocalConfirmed;

  /// No description provided for @recordingDeviceDeleteKept.
  ///
  /// In zh, this message translates to:
  /// **'设备录音已保留'**
  String get recordingDeviceDeleteKept;

  /// No description provided for @recordingEmptyHintLive.
  ///
  /// In zh, this message translates to:
  /// **'本段录音还没有文字稿'**
  String get recordingEmptyHintLive;

  /// No description provided for @recordingEmptyHintLiveTranscribing.
  ///
  /// In zh, this message translates to:
  /// **'正在监听并实时转写，停顿后显示文字…'**
  String get recordingEmptyHintLiveTranscribing;

  /// No description provided for @recordingEmptyHintLiveLoadingModel.
  ///
  /// In zh, this message translates to:
  /// **'正在加载本地语音模型…'**
  String get recordingEmptyHintLiveLoadingModel;

  /// No description provided for @recordingEmptyHintFinalizing.
  ///
  /// In zh, this message translates to:
  /// **'录音保存后即可播放'**
  String get recordingEmptyHintFinalizing;

  /// No description provided for @recordingEmptyHintUnknown.
  ///
  /// In zh, this message translates to:
  /// **'录音状态确认后即可播放'**
  String get recordingEmptyHintUnknown;

  /// No description provided for @recordingEmptyHintDownload.
  ///
  /// In zh, this message translates to:
  /// **'下载录音后即可播放'**
  String get recordingEmptyHintDownload;

  /// No description provided for @recordingEmptyHintNone.
  ///
  /// In zh, this message translates to:
  /// **'这段录音没有文字稿'**
  String get recordingEmptyHintNone;

  /// No description provided for @libraryTabLocal.
  ///
  /// In zh, this message translates to:
  /// **'本地'**
  String get libraryTabLocal;

  /// No description provided for @libraryTabLocalCount.
  ///
  /// In zh, this message translates to:
  /// **'本地 ({count})'**
  String libraryTabLocalCount(int count);

  /// No description provided for @libraryTabDevice.
  ///
  /// In zh, this message translates to:
  /// **'设备端'**
  String get libraryTabDevice;

  /// No description provided for @libraryTabDeviceCount.
  ///
  /// In zh, this message translates to:
  /// **'设备端 ({count})'**
  String libraryTabDeviceCount(int count);

  /// No description provided for @librarySelectedCount.
  ///
  /// In zh, this message translates to:
  /// **'已选 {count} 项'**
  String librarySelectedCount(int count);

  /// No description provided for @librarySelectedCountShort.
  ///
  /// In zh, this message translates to:
  /// **'{count} 项'**
  String librarySelectedCountShort(int count);

  /// No description provided for @librarySelectAll.
  ///
  /// In zh, this message translates to:
  /// **'全选'**
  String get librarySelectAll;

  /// No description provided for @libraryClearSelection.
  ///
  /// In zh, this message translates to:
  /// **'清空'**
  String get libraryClearSelection;

  /// No description provided for @libraryBleDownloadOneByOne.
  ///
  /// In zh, this message translates to:
  /// **'通过蓝牙逐个下载…'**
  String get libraryBleDownloadOneByOne;

  /// No description provided for @libraryRename.
  ///
  /// In zh, this message translates to:
  /// **'重命名'**
  String get libraryRename;

  /// No description provided for @libraryDeleting.
  ///
  /// In zh, this message translates to:
  /// **'删除中…'**
  String get libraryDeleting;

  /// No description provided for @libraryDeleteSelected.
  ///
  /// In zh, this message translates to:
  /// **'删除所选'**
  String get libraryDeleteSelected;

  /// No description provided for @libraryCancelSelection.
  ///
  /// In zh, this message translates to:
  /// **'取消选择'**
  String get libraryCancelSelection;

  /// No description provided for @libraryBatchStopping.
  ///
  /// In zh, this message translates to:
  /// **'正在停止批量下载…'**
  String get libraryBatchStopping;

  /// No description provided for @libraryBatchPreparing.
  ///
  /// In zh, this message translates to:
  /// **'正在准备批量下载…'**
  String get libraryBatchPreparing;

  /// No description provided for @libraryBatchStoppingCurrentItem.
  ///
  /// In zh, this message translates to:
  /// **'正在停止…（当前项完成后停止）'**
  String get libraryBatchStoppingCurrentItem;

  /// No description provided for @libraryBatchDownloading.
  ///
  /// In zh, this message translates to:
  /// **'正在下载 {index}/{total}… {label}'**
  String libraryBatchDownloading(int index, int total, String label);

  /// No description provided for @libraryStop.
  ///
  /// In zh, this message translates to:
  /// **'停止'**
  String get libraryStop;

  /// No description provided for @libraryHiddenSelectionHint.
  ///
  /// In zh, this message translates to:
  /// **'其中 {count} 项不在当前搜索结果中（已一并选中）'**
  String libraryHiddenSelectionHint(int count);

  /// No description provided for @libraryRetry.
  ///
  /// In zh, this message translates to:
  /// **'重试'**
  String get libraryRetry;

  /// No description provided for @libraryStorageDevice.
  ///
  /// In zh, this message translates to:
  /// **'设备存储 {device}'**
  String libraryStorageDevice(String device);

  /// No description provided for @libraryStorageLocal.
  ///
  /// In zh, this message translates to:
  /// **'本地 {local}'**
  String libraryStorageLocal(String local);

  /// No description provided for @libraryStorageSummaryCompact.
  ///
  /// In zh, this message translates to:
  /// **'设备存储 {device} · 本地 {local}'**
  String libraryStorageSummaryCompact(String device, String local);

  /// No description provided for @libraryStorageSummaryCompactPending.
  ///
  /// In zh, this message translates to:
  /// **'设备存储 {device} · 本地 {local} · {pending}'**
  String libraryStorageSummaryCompactPending(
    String device,
    String local,
    String pending,
  );

  /// No description provided for @libraryAutoDeleteEnabled.
  ///
  /// In zh, this message translates to:
  /// **'用完自动清理设备录音：开'**
  String get libraryAutoDeleteEnabled;

  /// No description provided for @libraryAutoDeleteDisabled.
  ///
  /// In zh, this message translates to:
  /// **'用完自动清理设备录音：关'**
  String get libraryAutoDeleteDisabled;

  /// No description provided for @librarySortNewest.
  ///
  /// In zh, this message translates to:
  /// **'最新优先'**
  String get librarySortNewest;

  /// No description provided for @librarySortOldest.
  ///
  /// In zh, this message translates to:
  /// **'最早优先'**
  String get librarySortOldest;

  /// No description provided for @librarySortName.
  ///
  /// In zh, this message translates to:
  /// **'名称'**
  String get librarySortName;

  /// No description provided for @librarySortDuration.
  ///
  /// In zh, this message translates to:
  /// **'时长'**
  String get librarySortDuration;

  /// No description provided for @librarySortStatusNewest.
  ///
  /// In zh, this message translates to:
  /// **'按时间 · 新→旧'**
  String get librarySortStatusNewest;

  /// No description provided for @librarySortStatusOldest.
  ///
  /// In zh, this message translates to:
  /// **'按时间 · 旧→新'**
  String get librarySortStatusOldest;

  /// No description provided for @librarySortStatusName.
  ///
  /// In zh, this message translates to:
  /// **'按名称'**
  String get librarySortStatusName;

  /// No description provided for @librarySortStatusDuration.
  ///
  /// In zh, this message translates to:
  /// **'按时长'**
  String get librarySortStatusDuration;

  /// No description provided for @librarySortTooltip.
  ///
  /// In zh, this message translates to:
  /// **'排序'**
  String get librarySortTooltip;

  /// No description provided for @librarySortTooltipWithStatus.
  ///
  /// In zh, this message translates to:
  /// **'排序：{status}'**
  String librarySortTooltipWithStatus(String status);

  /// No description provided for @libraryDone.
  ///
  /// In zh, this message translates to:
  /// **'完成'**
  String get libraryDone;

  /// No description provided for @librarySelect.
  ///
  /// In zh, this message translates to:
  /// **'选择'**
  String get librarySelect;

  /// No description provided for @libraryClearSearch.
  ///
  /// In zh, this message translates to:
  /// **'清除搜索'**
  String get libraryClearSearch;

  /// No description provided for @libraryPlay.
  ///
  /// In zh, this message translates to:
  /// **'播放'**
  String get libraryPlay;

  /// No description provided for @libraryRenameMenu.
  ///
  /// In zh, this message translates to:
  /// **'重命名…'**
  String get libraryRenameMenu;

  /// No description provided for @libraryCancelTranscribe.
  ///
  /// In zh, this message translates to:
  /// **'取消转写'**
  String get libraryCancelTranscribe;

  /// No description provided for @libraryRetranscribe.
  ///
  /// In zh, this message translates to:
  /// **'重新转写'**
  String get libraryRetranscribe;

  /// No description provided for @libraryTranscribe.
  ///
  /// In zh, this message translates to:
  /// **'转写'**
  String get libraryTranscribe;

  /// No description provided for @libraryEncryptedCannotTranscribe.
  ///
  /// In zh, this message translates to:
  /// **'加密未解密，无法转写'**
  String get libraryEncryptedCannotTranscribe;

  /// No description provided for @libraryRevealInFinder.
  ///
  /// In zh, this message translates to:
  /// **'在 Finder 中显示'**
  String get libraryRevealInFinder;

  /// No description provided for @libraryShareMenu.
  ///
  /// In zh, this message translates to:
  /// **'分享…'**
  String get libraryShareMenu;

  /// No description provided for @libraryDeleteMenu.
  ///
  /// In zh, this message translates to:
  /// **'删除…'**
  String get libraryDeleteMenu;

  /// No description provided for @libraryRowSemantics.
  ///
  /// In zh, this message translates to:
  /// **'{title}，{detail}'**
  String libraryRowSemantics(String title, String detail);

  /// No description provided for @libraryRowSemanticsExtra.
  ///
  /// In zh, this message translates to:
  /// **'{title}，{detail}，{extra}'**
  String libraryRowSemanticsExtra(String title, String detail, String extra);

  /// No description provided for @libraryRowSemanticsStatusDate.
  ///
  /// In zh, this message translates to:
  /// **'{title}，{duration}，{status}，{date}'**
  String libraryRowSemanticsStatusDate(
    String title,
    String duration,
    String status,
    String date,
  );

  /// No description provided for @libraryActionMenu.
  ///
  /// In zh, this message translates to:
  /// **'操作菜单'**
  String get libraryActionMenu;

  /// No description provided for @libraryCancellingTranscription.
  ///
  /// In zh, this message translates to:
  /// **'正在取消转写…'**
  String get libraryCancellingTranscription;

  /// No description provided for @libraryPreparingTranscription.
  ///
  /// In zh, this message translates to:
  /// **'准备转写…'**
  String get libraryPreparingTranscription;

  /// No description provided for @libraryTranscribingPercent.
  ///
  /// In zh, this message translates to:
  /// **'转写中 {percent}%'**
  String libraryTranscribingPercent(int percent);

  /// No description provided for @libraryLockedSelectAfterSave.
  ///
  /// In zh, this message translates to:
  /// **'录音保存后可选择'**
  String get libraryLockedSelectAfterSave;

  /// No description provided for @libraryRenameRecordingTitle.
  ///
  /// In zh, this message translates to:
  /// **'重命名录音'**
  String get libraryRenameRecordingTitle;

  /// No description provided for @libraryRecordingNameLabel.
  ///
  /// In zh, this message translates to:
  /// **'录音名称'**
  String get libraryRecordingNameLabel;

  /// No description provided for @librarySave.
  ///
  /// In zh, this message translates to:
  /// **'保存'**
  String get librarySave;

  /// No description provided for @libraryDeviceRenameUnsupported.
  ///
  /// In zh, this message translates to:
  /// **'设备端名称由录音 ID 生成，暂不支持重命名'**
  String get libraryDeviceRenameUnsupported;

  /// No description provided for @libraryDownload.
  ///
  /// In zh, this message translates to:
  /// **'下载'**
  String get libraryDownload;

  /// No description provided for @libraryDeviceRowSemanticsDownloaded.
  ///
  /// In zh, this message translates to:
  /// **'{title}，{size}，已下载'**
  String libraryDeviceRowSemanticsDownloaded(String title, String size);

  /// No description provided for @libraryDeviceMetaDownloaded.
  ///
  /// In zh, this message translates to:
  /// **'{size} · 已下载'**
  String libraryDeviceMetaDownloaded(String size);

  /// No description provided for @libraryCancelDownload.
  ///
  /// In zh, this message translates to:
  /// **'取消下载'**
  String get libraryCancelDownload;

  /// No description provided for @libraryDownloaded.
  ///
  /// In zh, this message translates to:
  /// **'已下载'**
  String get libraryDownloaded;

  /// No description provided for @libraryDownloading.
  ///
  /// In zh, this message translates to:
  /// **'正在下载'**
  String get libraryDownloading;

  /// No description provided for @libraryDownloadOverBluetooth.
  ///
  /// In zh, this message translates to:
  /// **'通过蓝牙下载'**
  String get libraryDownloadOverBluetooth;

  /// No description provided for @libraryDeletingDevice.
  ///
  /// In zh, this message translates to:
  /// **'正在删除'**
  String get libraryDeletingDevice;

  /// No description provided for @libraryDeleteOnDevice.
  ///
  /// In zh, this message translates to:
  /// **'在设备上删除'**
  String get libraryDeleteOnDevice;

  /// No description provided for @libraryShareTitle.
  ///
  /// In zh, this message translates to:
  /// **'保存或分享录音'**
  String get libraryShareTitle;

  /// No description provided for @libraryShareSubject.
  ///
  /// In zh, this message translates to:
  /// **'录音导出'**
  String get libraryShareSubject;

  /// No description provided for @libraryShareFailedCount.
  ///
  /// In zh, this message translates to:
  /// **'无法分享：{count} 个文件无法导出，请检查文件后重试'**
  String libraryShareFailedCount(int count);

  /// No description provided for @libraryShareMenuFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法打开分享菜单，请重试'**
  String get libraryShareMenuFailed;

  /// No description provided for @libraryDeleteLocalSingleTitle.
  ///
  /// In zh, this message translates to:
  /// **'删除这个本地录音？'**
  String get libraryDeleteLocalSingleTitle;

  /// No description provided for @libraryDeleteLocalBatchTitle.
  ///
  /// In zh, this message translates to:
  /// **'删除所选录音？'**
  String get libraryDeleteLocalBatchTitle;

  /// No description provided for @libraryDeleteLocalSingleBody.
  ///
  /// In zh, this message translates to:
  /// **'将永久删除这个本地录音，以及对应的文字稿/说话人姓名/翻译；同一录音的 .wav/.opus/.ogg/.opus.bin 副本会一并删除。此操作无法撤销。'**
  String get libraryDeleteLocalSingleBody;

  /// No description provided for @libraryDeleteLocalBatchBody.
  ///
  /// In zh, this message translates to:
  /// **'将永久删除所选的 {count} 个本地录音，以及对应的文字稿/说话人姓名/翻译；同一录音的 .wav/.opus/.ogg/.opus.bin 副本会一并删除。此操作无法撤销。'**
  String libraryDeleteLocalBatchBody(int count);

  /// No description provided for @libraryDeleteLocalBatchBodyHidden.
  ///
  /// In zh, this message translates to:
  /// **'将永久删除所选的 {count} 个本地录音，以及对应的文字稿/说话人姓名/翻译；同一录音的 .wav/.opus/.ogg/.opus.bin 副本会一并删除。此操作无法撤销。\n其中 {hiddenCount} 项不在当前搜索结果中，已一并选中。'**
  String libraryDeleteLocalBatchBodyHidden(int count, int hiddenCount);

  /// No description provided for @libraryDelete.
  ///
  /// In zh, this message translates to:
  /// **'删除'**
  String get libraryDelete;

  /// No description provided for @libraryDeleteFailed.
  ///
  /// In zh, this message translates to:
  /// **'删除失败，请重试'**
  String get libraryDeleteFailed;

  /// No description provided for @libraryDeletedCount.
  ///
  /// In zh, this message translates to:
  /// **'已删除 {count} 个录音'**
  String libraryDeletedCount(int count);

  /// No description provided for @libraryDeletedWithFailures.
  ///
  /// In zh, this message translates to:
  /// **'已删除 {deleted} 个录音，{failed} 个失败'**
  String libraryDeletedWithFailures(int deleted, int failed);

  /// No description provided for @libraryRenameFailedGeneric.
  ///
  /// In zh, this message translates to:
  /// **'无法重命名，请检查名称后重试'**
  String get libraryRenameFailedGeneric;

  /// No description provided for @libraryRenamedCount.
  ///
  /// In zh, this message translates to:
  /// **'已重命名 {count} 个录音'**
  String libraryRenamedCount(int count);

  /// No description provided for @libraryNothingToRename.
  ///
  /// In zh, this message translates to:
  /// **'没有需要重命名的录音'**
  String get libraryNothingToRename;

  /// No description provided for @libraryRenamedWithFailures.
  ///
  /// In zh, this message translates to:
  /// **'已重命名 {renamed} 个录音，{failed} 个失败'**
  String libraryRenamedWithFailures(int renamed, int failed);

  /// No description provided for @libraryRenameFailedCount.
  ///
  /// In zh, this message translates to:
  /// **'{count} 个重命名失败'**
  String libraryRenameFailedCount(int count);

  /// No description provided for @librarySearchLocalHint.
  ///
  /// In zh, this message translates to:
  /// **'搜索标题或文字稿'**
  String get librarySearchLocalHint;

  /// No description provided for @librarySavingLabel.
  ///
  /// In zh, this message translates to:
  /// **'保存中…'**
  String get librarySavingLabel;

  /// No description provided for @librarySaveSelected.
  ///
  /// In zh, this message translates to:
  /// **'保存所选'**
  String get librarySaveSelected;

  /// No description provided for @libraryLocalListStale.
  ///
  /// In zh, this message translates to:
  /// **'刷新本地列表失败，列表可能不是最新'**
  String get libraryLocalListStale;

  /// No description provided for @libraryReloadingLocalList.
  ///
  /// In zh, this message translates to:
  /// **'正在重新读取本地库…'**
  String get libraryReloadingLocalList;

  /// No description provided for @libraryLoadingLocal.
  ///
  /// In zh, this message translates to:
  /// **'正在读取本地录音…'**
  String get libraryLoadingLocal;

  /// No description provided for @libraryLocalLoadFailedTitle.
  ///
  /// In zh, this message translates to:
  /// **'无法读取本地录音'**
  String get libraryLocalLoadFailedTitle;

  /// No description provided for @libraryLocalLoadFailedBody.
  ///
  /// In zh, this message translates to:
  /// **'本地目录暂时不可用，请重试。'**
  String get libraryLocalLoadFailedBody;

  /// No description provided for @libraryLocalEmptyTitle.
  ///
  /// In zh, this message translates to:
  /// **'暂无本地录音'**
  String get libraryLocalEmptyTitle;

  /// No description provided for @libraryLocalEmptyBody.
  ///
  /// In zh, this message translates to:
  /// **'用设备开始录音，或在「设备端」下载已有录音。'**
  String get libraryLocalEmptyBody;

  /// No description provided for @libraryViewDeviceTab.
  ///
  /// In zh, this message translates to:
  /// **'查看设备端'**
  String get libraryViewDeviceTab;

  /// No description provided for @libraryNoMatchesTitle.
  ///
  /// In zh, this message translates to:
  /// **'没有匹配的录音'**
  String get libraryNoMatchesTitle;

  /// No description provided for @libraryNoMatchesBody.
  ///
  /// In zh, this message translates to:
  /// **'换个关键词试试，或清除搜索。'**
  String get libraryNoMatchesBody;

  /// No description provided for @libraryRefreshBlockedExporting.
  ///
  /// In zh, this message translates to:
  /// **'正在导出或下载，完成后可刷新设备列表'**
  String get libraryRefreshBlockedExporting;

  /// No description provided for @libraryDeleteDeviceBatchTitle.
  ///
  /// In zh, this message translates to:
  /// **'删除设备端录音？'**
  String get libraryDeleteDeviceBatchTitle;

  /// No description provided for @libraryDeleteDeviceSingleTitle.
  ///
  /// In zh, this message translates to:
  /// **'删除这个设备端录音？'**
  String get libraryDeleteDeviceSingleTitle;

  /// No description provided for @libraryDeleteDeviceBatchBody.
  ///
  /// In zh, this message translates to:
  /// **'将删除设备上的 {count} 个录音；其中 {missingLocal} 个尚未保存到本地，删除后无法恢复。本地已保存的 {local} 个不受影响。'**
  String libraryDeleteDeviceBatchBody(int count, int missingLocal, int local);

  /// No description provided for @libraryDeleteDeviceBatchBodyHidden.
  ///
  /// In zh, this message translates to:
  /// **'将删除设备上的 {count} 个录音；其中 {missingLocal} 个尚未保存到本地，删除后无法恢复。本地已保存的 {local} 个不受影响。\n其中 {hiddenCount} 项不在当前搜索结果中，已一并选中。'**
  String libraryDeleteDeviceBatchBodyHidden(
    int count,
    int missingLocal,
    int local,
    int hiddenCount,
  );

  /// No description provided for @libraryDeletedDeviceCount.
  ///
  /// In zh, this message translates to:
  /// **'已删除 {count} 个设备端录音'**
  String libraryDeletedDeviceCount(int count);

  /// No description provided for @libraryRetryUnconfirmed.
  ///
  /// In zh, this message translates to:
  /// **'重试未确认项'**
  String get libraryRetryUnconfirmed;

  /// No description provided for @libraryAllSelectedHaveLocalCopy.
  ///
  /// In zh, this message translates to:
  /// **'所选录音均已有完整本地副本'**
  String get libraryAllSelectedHaveLocalCopy;

  /// No description provided for @libraryBleDownloadDialogTitle.
  ///
  /// In zh, this message translates to:
  /// **'通过蓝牙逐个下载'**
  String get libraryBleDownloadDialogTitle;

  /// No description provided for @libraryBleDownloadDialogBody.
  ///
  /// In zh, this message translates to:
  /// **'将逐个下载所选的 {count} 个录音；期间请保持设备连接。可随时停止，当前项会先完成。'**
  String libraryBleDownloadDialogBody(int count);

  /// No description provided for @libraryStartDownload.
  ///
  /// In zh, this message translates to:
  /// **'开始下载'**
  String get libraryStartDownload;

  /// No description provided for @libraryBatchStoppedSummary.
  ///
  /// In zh, this message translates to:
  /// **'已停止批量下载；已下载 {downloaded} 个'**
  String libraryBatchStoppedSummary(int downloaded);

  /// No description provided for @libraryBatchStoppedWithFailure.
  ///
  /// In zh, this message translates to:
  /// **'已停止批量下载；已下载 {downloaded} 个；{failed} 个失败（{reason}）'**
  String libraryBatchStoppedWithFailure(
    int downloaded,
    int failed,
    String reason,
  );

  /// No description provided for @libraryBatchDownloadedCount.
  ///
  /// In zh, this message translates to:
  /// **'已下载 {downloaded} 个'**
  String libraryBatchDownloadedCount(int downloaded);

  /// No description provided for @libraryBatchDownloadedSkipped.
  ///
  /// In zh, this message translates to:
  /// **'已下载 {downloaded} 个；{skipped} 个已有本地副本'**
  String libraryBatchDownloadedSkipped(int downloaded, int skipped);

  /// No description provided for @libraryBatchDownloadedPending.
  ///
  /// In zh, this message translates to:
  /// **'已下载 {downloaded} 个；{pending} 个未完成'**
  String libraryBatchDownloadedPending(int downloaded, int pending);

  /// No description provided for @libraryBatchDownloadedSkippedPending.
  ///
  /// In zh, this message translates to:
  /// **'已下载 {downloaded} 个；{skipped} 个已有本地副本；{pending} 个未完成'**
  String libraryBatchDownloadedSkippedPending(
    int downloaded,
    int skipped,
    int pending,
  );

  /// No description provided for @libraryRetryUnfinished.
  ///
  /// In zh, this message translates to:
  /// **'重试未完成'**
  String get libraryRetryUnfinished;

  /// No description provided for @libraryBlockedBatchDownloading.
  ///
  /// In zh, this message translates to:
  /// **'正在批量下载'**
  String get libraryBlockedBatchDownloading;

  /// No description provided for @libraryBlockedTakeUnknown.
  ///
  /// In zh, this message translates to:
  /// **'录音状态待确认，请先结束录音'**
  String get libraryBlockedTakeUnknown;

  /// No description provided for @libraryBlockedNoSelection.
  ///
  /// In zh, this message translates to:
  /// **'请先选择录音'**
  String get libraryBlockedNoSelection;

  /// No description provided for @libraryBlockedWaitForSave.
  ///
  /// In zh, this message translates to:
  /// **'录音保存后再下载'**
  String get libraryBlockedWaitForSave;

  /// No description provided for @libraryBlockedNotConnected.
  ///
  /// In zh, this message translates to:
  /// **'请先连接设备'**
  String get libraryBlockedNotConnected;

  /// No description provided for @libraryBlockedTransferBusy.
  ///
  /// In zh, this message translates to:
  /// **'当前传输结束后再下载'**
  String get libraryBlockedTransferBusy;

  /// No description provided for @libraryUnknownTakeBanner.
  ///
  /// In zh, this message translates to:
  /// **'录音状态待确认：请先结束录音，确认设备状态后再下载或删除设备端录音。'**
  String get libraryUnknownTakeBanner;

  /// No description provided for @libraryDownloadAllOverWifi.
  ///
  /// In zh, this message translates to:
  /// **'通过 Wi-Fi 下载全部'**
  String get libraryDownloadAllOverWifi;

  /// No description provided for @librarySearchDeviceHint.
  ///
  /// In zh, this message translates to:
  /// **'搜索录音'**
  String get librarySearchDeviceHint;

  /// No description provided for @librarySelectedAlreadyDownloaded.
  ///
  /// In zh, this message translates to:
  /// **'所选已下载'**
  String get librarySelectedAlreadyDownloaded;

  /// No description provided for @libraryDownloadSelected.
  ///
  /// In zh, this message translates to:
  /// **'下载所选'**
  String get libraryDownloadSelected;

  /// No description provided for @libraryDeviceSelectionBusyHint.
  ///
  /// In zh, this message translates to:
  /// **'正在处理，可用搜索行的「完成」退出选择'**
  String get libraryDeviceSelectionBusyHint;

  /// No description provided for @libraryDeviceListStale.
  ///
  /// In zh, this message translates to:
  /// **'刷新设备列表失败，列表可能不是最新'**
  String get libraryDeviceListStale;

  /// No description provided for @libraryReloadingDeviceList.
  ///
  /// In zh, this message translates to:
  /// **'正在重新读取设备列表…'**
  String get libraryReloadingDeviceList;

  /// No description provided for @libraryDeviceListRefreshBlocked.
  ///
  /// In zh, this message translates to:
  /// **'正在导出或下载，完成后再刷新列表'**
  String get libraryDeviceListRefreshBlocked;

  /// No description provided for @libraryDeviceDisconnectedBody.
  ///
  /// In zh, this message translates to:
  /// **'扫描附近的 soundcore Work（D3200）并连接，即可列出设备端录音。'**
  String get libraryDeviceDisconnectedBody;

  /// No description provided for @libraryScanDevices.
  ///
  /// In zh, this message translates to:
  /// **'扫描设备'**
  String get libraryScanDevices;

  /// No description provided for @libraryDeviceLoadFailedTitle.
  ///
  /// In zh, this message translates to:
  /// **'无法获取录音列表'**
  String get libraryDeviceLoadFailedTitle;

  /// No description provided for @libraryDeviceLoadFailedBody.
  ///
  /// In zh, this message translates to:
  /// **'请检查设备连接后重试，或下拉刷新。'**
  String get libraryDeviceLoadFailedBody;

  /// No description provided for @libraryDeviceEmptyTitle.
  ///
  /// In zh, this message translates to:
  /// **'设备上暂无录音'**
  String get libraryDeviceEmptyTitle;

  /// No description provided for @libraryDeviceEmptyBody.
  ///
  /// In zh, this message translates to:
  /// **'下拉刷新录音列表。'**
  String get libraryDeviceEmptyBody;

  /// No description provided for @libraryRefresh.
  ///
  /// In zh, this message translates to:
  /// **'刷新'**
  String get libraryRefresh;

  /// No description provided for @libraryErrorDetailsTitle.
  ///
  /// In zh, this message translates to:
  /// **'错误详情'**
  String get libraryErrorDetailsTitle;

  /// No description provided for @libraryExportSavedPaths.
  ///
  /// In zh, this message translates to:
  /// **'已保存到应用 Documents/AnkerRecorder/exports\n{savedNames}'**
  String libraryExportSavedPaths(String savedNames);

  /// No description provided for @libraryExportSavedPathsMore.
  ///
  /// In zh, this message translates to:
  /// **'已保存到应用 Documents/AnkerRecorder/exports\n{savedNames} 等 {count} 个'**
  String libraryExportSavedPathsMore(String savedNames, int count);

  /// No description provided for @libraryVerifyingIntegrity.
  ///
  /// In zh, this message translates to:
  /// **'正在校验文件完整性…'**
  String get libraryVerifyingIntegrity;

  /// No description provided for @libraryExportIncomplete.
  ///
  /// In zh, this message translates to:
  /// **'导出未完成'**
  String get libraryExportIncomplete;

  /// No description provided for @libraryFileProgress.
  ///
  /// In zh, this message translates to:
  /// **'文件 {current} / {total}'**
  String libraryFileProgress(int current, int total);

  /// No description provided for @libraryFileProgressWithBytes.
  ///
  /// In zh, this message translates to:
  /// **'文件 {current} / {total} · {received} / {expected} KB'**
  String libraryFileProgressWithBytes(
    int current,
    int total,
    String received,
    String expected,
  );

  /// No description provided for @libraryPendingContinueFailed.
  ///
  /// In zh, this message translates to:
  /// **'未能开始继续导出：请确认设备已连接，且当前没有录音或传输。'**
  String get libraryPendingContinueFailed;

  /// No description provided for @libraryPendingManualContinueFailed.
  ///
  /// In zh, this message translates to:
  /// **'未能开始继续导出：请确认已加入设备热点后重试。'**
  String get libraryPendingManualContinueFailed;

  /// No description provided for @libraryPendingDiscardFailed.
  ///
  /// In zh, this message translates to:
  /// **'未能丢弃续传计划，请稍后重试。'**
  String get libraryPendingDiscardFailed;

  /// No description provided for @libraryCancelExportFailed.
  ///
  /// In zh, this message translates to:
  /// **'取消导出失败：{error}'**
  String libraryCancelExportFailed(String error);

  /// No description provided for @libraryPendingDiscardFailedWithDetail.
  ///
  /// In zh, this message translates to:
  /// **'未能丢弃续传计划：{error}'**
  String libraryPendingDiscardFailedWithDetail(String error);

  /// No description provided for @libraryContinueBlockedNotConnected.
  ///
  /// In zh, this message translates to:
  /// **'请先连接设备后再继续导出'**
  String get libraryContinueBlockedNotConnected;

  /// No description provided for @libraryContinueBlockedRecording.
  ///
  /// In zh, this message translates to:
  /// **'录音保存完成后再继续导出'**
  String get libraryContinueBlockedRecording;

  /// No description provided for @libraryContinueBlockedTransfer.
  ///
  /// In zh, this message translates to:
  /// **'当前传输结束后再继续导出'**
  String get libraryContinueBlockedTransfer;

  /// No description provided for @libraryContinueBlockedExport.
  ///
  /// In zh, this message translates to:
  /// **'当前导出结束后再继续'**
  String get libraryContinueBlockedExport;

  /// No description provided for @libraryContinueBlockedDeviceBusy.
  ///
  /// In zh, this message translates to:
  /// **'设备忙碌中，请稍后再继续导出'**
  String get libraryContinueBlockedDeviceBusy;

  /// No description provided for @libraryContinuingExport.
  ///
  /// In zh, this message translates to:
  /// **'正在继续导出…'**
  String get libraryContinuingExport;

  /// No description provided for @libraryPendingExportTitle.
  ///
  /// In zh, this message translates to:
  /// **'上次导出未完成'**
  String get libraryPendingExportTitle;

  /// No description provided for @libraryPendingExportBody.
  ///
  /// In zh, this message translates to:
  /// **'继续会重新开启设备热点并传输剩余文件；丢弃不会删除已导出的文件。'**
  String get libraryPendingExportBody;

  /// No description provided for @libraryDiscardingPendingPlan.
  ///
  /// In zh, this message translates to:
  /// **'正在丢弃续传计划…'**
  String get libraryDiscardingPendingPlan;

  /// No description provided for @libraryCancellingExport.
  ///
  /// In zh, this message translates to:
  /// **'正在取消导出…'**
  String get libraryCancellingExport;

  /// No description provided for @libraryPreparingResumeExport.
  ///
  /// In zh, this message translates to:
  /// **'正在准备继续导出…'**
  String get libraryPreparingResumeExport;

  /// No description provided for @libraryPendingSsidValue.
  ///
  /// In zh, this message translates to:
  /// **'SSID：{ssid}'**
  String libraryPendingSsidValue(String ssid);

  /// No description provided for @libraryPendingPasswordValue.
  ///
  /// In zh, this message translates to:
  /// **'密码：{password}'**
  String libraryPendingPasswordValue(String password);

  /// Continue action in the pending export banner and export resume prompts; distinct from recording resume (commonResume).
  ///
  /// In zh, this message translates to:
  /// **'继续'**
  String get libraryContinue;

  /// No description provided for @libraryDiscard.
  ///
  /// In zh, this message translates to:
  /// **'丢弃'**
  String get libraryDiscard;

  /// No description provided for @wifiSheetSavedCount.
  ///
  /// In zh, this message translates to:
  /// **'已保存 {count} 个文件'**
  String wifiSheetSavedCount(int count);

  /// No description provided for @wifiSheetSavedCountBle.
  ///
  /// In zh, this message translates to:
  /// **'已保存 {count} 个文件 蓝牙已断开，正在自动重连…'**
  String wifiSheetSavedCountBle(int count);

  /// No description provided for @wifiSheetIosOpenSettingsHint.
  ///
  /// In zh, this message translates to:
  /// **'请返回「设置」首页，点击「无线局域网」加入热点'**
  String get wifiSheetIosOpenSettingsHint;

  /// No description provided for @wifiSheetJoinHintClipboard.
  ///
  /// In zh, this message translates to:
  /// **'网络名称：{ssid}\n密码：{password}\n（若列表里找不到，用「其他…」手动加入，可能为隐藏网络）'**
  String wifiSheetJoinHintClipboard(String ssid, String password);

  /// No description provided for @wifiSheetCopiedCredentials.
  ///
  /// In zh, this message translates to:
  /// **'已复制 SSID 与密码'**
  String get wifiSheetCopiedCredentials;

  /// No description provided for @wifiSheetCopiedSsid.
  ///
  /// In zh, this message translates to:
  /// **'已复制 SSID'**
  String get wifiSheetCopiedSsid;

  /// No description provided for @wifiSheetCopiedPassword.
  ///
  /// In zh, this message translates to:
  /// **'已复制 密码'**
  String get wifiSheetCopiedPassword;

  /// No description provided for @wifiSheetCopiedEndpoint.
  ///
  /// In zh, this message translates to:
  /// **'已复制 端点'**
  String get wifiSheetCopiedEndpoint;

  /// No description provided for @wifiSheetTitle.
  ///
  /// In zh, this message translates to:
  /// **'Wi‑Fi 导出'**
  String get wifiSheetTitle;

  /// No description provided for @wifiSheetTitleTransferring.
  ///
  /// In zh, this message translates to:
  /// **'正在导出…'**
  String get wifiSheetTitleTransferring;

  /// No description provided for @wifiSheetStep1Title.
  ///
  /// In zh, this message translates to:
  /// **'设备已应答热点（IP 已就绪）'**
  String get wifiSheetStep1Title;

  /// No description provided for @wifiSheetStep2Probing.
  ///
  /// In zh, this message translates to:
  /// **'正在检测热点…'**
  String get wifiSheetStep2Probing;

  /// No description provided for @wifiSheetStep2Connected.
  ///
  /// In zh, this message translates to:
  /// **'已连接到设备 Wi‑Fi'**
  String get wifiSheetStep2Connected;

  /// No description provided for @wifiSheetStep2Manual.
  ///
  /// In zh, this message translates to:
  /// **'手动加入热点（可能隐藏）'**
  String get wifiSheetStep2Manual;

  /// No description provided for @wifiSheetStep3TransferringFallback.
  ///
  /// In zh, this message translates to:
  /// **'传输文件中…'**
  String get wifiSheetStep3TransferringFallback;

  /// No description provided for @wifiSheetStep3Title.
  ///
  /// In zh, this message translates to:
  /// **'传输并保存到本机'**
  String get wifiSheetStep3Title;

  /// No description provided for @wifiSheetHotspotInfoCard.
  ///
  /// In zh, this message translates to:
  /// **'SSID「{ssid}」是发给录音豆的热点名（与飞书相同：WiFi-时间戳）。\n列表里经常看不到它——多为隐藏网络，请用系统「其他…」手动输入加入，不要只在「其他网络」列表里找。\n录音豆请保持开机并打开充电盒；热点为 2.4GHz，约需几秒才就绪。'**
  String wifiSheetHotspotInfoCard(String ssid);

  /// No description provided for @wifiSheetPasswordLabel.
  ///
  /// In zh, this message translates to:
  /// **'密码'**
  String get wifiSheetPasswordLabel;

  /// No description provided for @wifiSheetEndpointLabel.
  ///
  /// In zh, this message translates to:
  /// **'端点'**
  String get wifiSheetEndpointLabel;

  /// No description provided for @wifiSheetOpenWifiSettings.
  ///
  /// In zh, this message translates to:
  /// **'打开 Wi‑Fi 设置'**
  String get wifiSheetOpenWifiSettings;

  /// No description provided for @wifiSheetCopyCredentials.
  ///
  /// In zh, this message translates to:
  /// **'复制凭证'**
  String get wifiSheetCopyCredentials;

  /// No description provided for @wifiSheetAutoDetectNote.
  ///
  /// In zh, this message translates to:
  /// **'检测到设备热点网络后会自动开始导出；若未检测到，可手动加入热点后点下方按钮继续。检测仅检查本机网络，不会提前占用设备的 WebSocket 端口。'**
  String get wifiSheetAutoDetectNote;

  /// No description provided for @wifiSheetAutoStartNotice.
  ///
  /// In zh, this message translates to:
  /// **'已检测到设备网络，正在开始导出…'**
  String get wifiSheetAutoStartNotice;

  /// No description provided for @wifiSheetRejectedListSeparator.
  ///
  /// In zh, this message translates to:
  /// **'、'**
  String get wifiSheetRejectedListSeparator;

  /// No description provided for @wifiSheetExportFailedNoFiles.
  ///
  /// In zh, this message translates to:
  /// **'导出未完成，没有可用的本地文件。'**
  String get wifiSheetExportFailedNoFiles;

  /// No description provided for @wifiSheetExportingButton.
  ///
  /// In zh, this message translates to:
  /// **'导出中…'**
  String get wifiSheetExportingButton;

  /// No description provided for @wifiSheetStartExport.
  ///
  /// In zh, this message translates to:
  /// **'开始导出'**
  String get wifiSheetStartExport;

  /// No description provided for @wifiSheetJoinedWifiContinue.
  ///
  /// In zh, this message translates to:
  /// **'我已加入 Wi‑Fi — 继续'**
  String get wifiSheetJoinedWifiContinue;

  /// No description provided for @wifiSheetCancelExport.
  ///
  /// In zh, this message translates to:
  /// **'取消导出'**
  String get wifiSheetCancelExport;

  /// No description provided for @wifiSheetCopySsidTooltip.
  ///
  /// In zh, this message translates to:
  /// **'复制 SSID'**
  String get wifiSheetCopySsidTooltip;

  /// No description provided for @wifiSheetCopyPasswordTooltip.
  ///
  /// In zh, this message translates to:
  /// **'复制密码'**
  String get wifiSheetCopyPasswordTooltip;

  /// No description provided for @wifiSheetCopyEndpointTooltip.
  ///
  /// In zh, this message translates to:
  /// **'复制端点'**
  String get wifiSheetCopyEndpointTooltip;

  /// No description provided for @libraryDeleteDeviceSingleHasLocalBody.
  ///
  /// In zh, this message translates to:
  /// **'本地已保存副本，删除设备上的这个录音不会影响本地文件。此操作无法撤销。'**
  String get libraryDeleteDeviceSingleHasLocalBody;

  /// No description provided for @libraryDeleteDeviceSingleNoLocalBody.
  ///
  /// In zh, this message translates to:
  /// **'尚未保存到本地，删除后无法恢复。\n将永久删除设备上的这个录音，此操作无法撤销。'**
  String get libraryDeleteDeviceSingleNoLocalBody;

  /// No description provided for @libraryDeletedDeviceSingle.
  ///
  /// In zh, this message translates to:
  /// **'已删除设备端录音'**
  String get libraryDeletedDeviceSingle;

  /// No description provided for @libraryDeleteDeviceUnconfirmed.
  ///
  /// In zh, this message translates to:
  /// **'删除未确认，设备端录音仍保留，请稍后重试'**
  String get libraryDeleteDeviceUnconfirmed;

  /// No description provided for @detailShareFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法分享，请重试'**
  String get detailShareFailed;

  /// No description provided for @detailSavedRecording.
  ///
  /// In zh, this message translates to:
  /// **'已保存录音'**
  String get detailSavedRecording;

  /// No description provided for @detailSavedRecordingWithTranscript.
  ///
  /// In zh, this message translates to:
  /// **'已保存录音和文字稿'**
  String get detailSavedRecordingWithTranscript;

  /// No description provided for @detailSaveFailed.
  ///
  /// In zh, this message translates to:
  /// **'保存失败，请重试'**
  String get detailSaveFailed;

  /// No description provided for @detailSaveError.
  ///
  /// In zh, this message translates to:
  /// **'无法保存，请重试'**
  String get detailSaveError;

  /// No description provided for @detailRenameFailedWithReason.
  ///
  /// In zh, this message translates to:
  /// **'无法重命名：{reason}'**
  String detailRenameFailedWithReason(String reason);

  /// No description provided for @detailWavExported.
  ///
  /// In zh, this message translates to:
  /// **'已导出 {name}'**
  String detailWavExported(String name);

  /// No description provided for @detailTranscribeCancelled.
  ///
  /// In zh, this message translates to:
  /// **'已取消转写'**
  String get detailTranscribeCancelled;

  /// No description provided for @detailDeletedOne.
  ///
  /// In zh, this message translates to:
  /// **'已删除 1 个录音'**
  String get detailDeletedOne;

  /// No description provided for @detailSpeakerNames.
  ///
  /// In zh, this message translates to:
  /// **'说话人姓名'**
  String get detailSpeakerNames;

  /// No description provided for @detailRenameSpeakerTitle.
  ///
  /// In zh, this message translates to:
  /// **'重命名说话人'**
  String get detailRenameSpeakerTitle;

  /// No description provided for @detailSpeakerNameRequired.
  ///
  /// In zh, this message translates to:
  /// **'请输入说话人姓名'**
  String get detailSpeakerNameRequired;

  /// No description provided for @detailSpeakerSaveFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法保存姓名，请重试'**
  String get detailSpeakerSaveFailed;

  /// No description provided for @detailShareTooltip.
  ///
  /// In zh, this message translates to:
  /// **'分享录音'**
  String get detailShareTooltip;

  /// No description provided for @detailMoreTooltip.
  ///
  /// In zh, this message translates to:
  /// **'更多操作'**
  String get detailMoreTooltip;

  /// No description provided for @detailMenuSave.
  ///
  /// In zh, this message translates to:
  /// **'保存录音'**
  String get detailMenuSave;

  /// No description provided for @detailMenuExportWav.
  ///
  /// In zh, this message translates to:
  /// **'导出为 WAV'**
  String get detailMenuExportWav;

  /// No description provided for @detailOriginalLabel.
  ///
  /// In zh, this message translates to:
  /// **'原文'**
  String get detailOriginalLabel;

  /// No description provided for @detailTranslationLabel.
  ///
  /// In zh, this message translates to:
  /// **'译文'**
  String get detailTranslationLabel;

  /// No description provided for @detailCopyTranslation.
  ///
  /// In zh, this message translates to:
  /// **'复制译文'**
  String get detailCopyTranslation;

  /// No description provided for @detailCopyOriginal.
  ///
  /// In zh, this message translates to:
  /// **'复制原文'**
  String get detailCopyOriginal;

  /// No description provided for @detailCopiedTranslation.
  ///
  /// In zh, this message translates to:
  /// **'已复制译文'**
  String get detailCopiedTranslation;

  /// No description provided for @detailCopiedOriginal.
  ///
  /// In zh, this message translates to:
  /// **'已复制原文'**
  String get detailCopiedOriginal;

  /// No description provided for @detailPause.
  ///
  /// In zh, this message translates to:
  /// **'暂停'**
  String get detailPause;

  /// No description provided for @detailEnd.
  ///
  /// In zh, this message translates to:
  /// **'结束'**
  String get detailEnd;

  /// No description provided for @detailInputLevel.
  ///
  /// In zh, this message translates to:
  /// **'输入电平'**
  String get detailInputLevel;

  /// No description provided for @detailInputFormat.
  ///
  /// In zh, this message translates to:
  /// **'48 kHz · 单声道'**
  String get detailInputFormat;

  /// No description provided for @detailSecondsAgo.
  ///
  /// In zh, this message translates to:
  /// **'{seconds} 秒前'**
  String detailSecondsAgo(int seconds);

  /// No description provided for @detailNow.
  ///
  /// In zh, this message translates to:
  /// **'现在'**
  String get detailNow;

  /// No description provided for @detailCancelling.
  ///
  /// In zh, this message translates to:
  /// **'正在取消…'**
  String get detailCancelling;

  /// No description provided for @detailEncryptedRawNotice.
  ///
  /// In zh, this message translates to:
  /// **'加密未解密，不可播放 · 可在设备端重新下载'**
  String get detailEncryptedRawNotice;

  /// No description provided for @detailFollowLatest.
  ///
  /// In zh, this message translates to:
  /// **'最新内容'**
  String get detailFollowLatest;

  /// No description provided for @detailDownloading.
  ///
  /// In zh, this message translates to:
  /// **'下载中…'**
  String get detailDownloading;

  /// No description provided for @detailDownloadRecording.
  ///
  /// In zh, this message translates to:
  /// **'下载录音'**
  String get detailDownloadRecording;

  /// No description provided for @detailReceivedKnown.
  ///
  /// In zh, this message translates to:
  /// **'已收 {received} / {expected}'**
  String detailReceivedKnown(String received, String expected);

  /// No description provided for @detailReceivedUnknownSize.
  ///
  /// In zh, this message translates to:
  /// **'已收 {received}（大小未知）'**
  String detailReceivedUnknownSize(String received);

  /// No description provided for @playerProgressLabel.
  ///
  /// In zh, this message translates to:
  /// **'播放进度'**
  String get playerProgressLabel;

  /// No description provided for @playerPauseTooltip.
  ///
  /// In zh, this message translates to:
  /// **'暂停播放（空格）'**
  String get playerPauseTooltip;

  /// No description provided for @playerPlayTooltip.
  ///
  /// In zh, this message translates to:
  /// **'播放录音（空格）'**
  String get playerPlayTooltip;

  /// No description provided for @playerBack5Tooltip.
  ///
  /// In zh, this message translates to:
  /// **'后退 5 秒（←）'**
  String get playerBack5Tooltip;

  /// No description provided for @playerForward5Tooltip.
  ///
  /// In zh, this message translates to:
  /// **'前进 5 秒（→）'**
  String get playerForward5Tooltip;

  /// No description provided for @playerSpeedTooltip.
  ///
  /// In zh, this message translates to:
  /// **'播放速度'**
  String get playerSpeedTooltip;

  /// No description provided for @batchRenameTokenOriginal.
  ///
  /// In zh, this message translates to:
  /// **'原名称'**
  String get batchRenameTokenOriginal;

  /// No description provided for @batchRenameTokenSequence.
  ///
  /// In zh, this message translates to:
  /// **'序号'**
  String get batchRenameTokenSequence;

  /// No description provided for @batchRenameTokenSequencePadded.
  ///
  /// In zh, this message translates to:
  /// **'序号:02'**
  String get batchRenameTokenSequencePadded;

  /// No description provided for @batchRenameTokenDate.
  ///
  /// In zh, this message translates to:
  /// **'日期'**
  String get batchRenameTokenDate;

  /// No description provided for @batchRenameTokenTime.
  ///
  /// In zh, this message translates to:
  /// **'时间'**
  String get batchRenameTokenTime;

  /// No description provided for @batchRenameDuplicateItem.
  ///
  /// In zh, this message translates to:
  /// **'与第 {index} 项重名'**
  String batchRenameDuplicateItem(int index);

  /// No description provided for @batchRenameFileExists.
  ///
  /// In zh, this message translates to:
  /// **'同名文件已存在'**
  String get batchRenameFileExists;

  /// No description provided for @batchRenameFailedUnknown.
  ///
  /// In zh, this message translates to:
  /// **'无法重命名，请稍后重试'**
  String get batchRenameFailedUnknown;

  /// No description provided for @batchRenameTitle.
  ///
  /// In zh, this message translates to:
  /// **'重命名 {count} 个录音'**
  String batchRenameTitle(int count);

  /// No description provided for @batchRenameInsertTokenTooltip.
  ///
  /// In zh, this message translates to:
  /// **'在光标处插入 {token}'**
  String batchRenameInsertTokenTooltip(String token);

  /// No description provided for @batchRenameTemplateLabel.
  ///
  /// In zh, this message translates to:
  /// **'模板'**
  String get batchRenameTemplateLabel;

  /// No description provided for @batchRenameTemplateHint.
  ///
  /// In zh, this message translates to:
  /// **'{date} 会议 {seq}'**
  String batchRenameTemplateHint(String date, String seq);

  /// No description provided for @batchRenameApplyToAll.
  ///
  /// In zh, this message translates to:
  /// **'应用到全部'**
  String get batchRenameApplyToAll;

  /// No description provided for @batchRenameResetTooltip.
  ///
  /// In zh, this message translates to:
  /// **'恢复初始模板'**
  String get batchRenameResetTooltip;

  /// No description provided for @batchRenameReset.
  ///
  /// In zh, this message translates to:
  /// **'重置'**
  String get batchRenameReset;

  /// No description provided for @batchRenameRowSemantics.
  ///
  /// In zh, this message translates to:
  /// **'第 {index} 项，后缀 {suffix}'**
  String batchRenameRowSemantics(int index, String suffix);

  /// No description provided for @batchRenameRowRenamed.
  ///
  /// In zh, this message translates to:
  /// **'{label}：已重命名为 {name}'**
  String batchRenameRowRenamed(String label, String name);

  /// No description provided for @batchRenameRowFailed.
  ///
  /// In zh, this message translates to:
  /// **'{label}：失败 · {reason}'**
  String batchRenameRowFailed(String label, String reason);

  /// No description provided for @batchRenameRowUnchanged.
  ///
  /// In zh, this message translates to:
  /// **'{label}：未修改'**
  String batchRenameRowUnchanged(String label);

  /// No description provided for @batchRenameProgress.
  ///
  /// In zh, this message translates to:
  /// **'正在重命名 {done}/{total}…'**
  String batchRenameProgress(int done, int total);

  /// No description provided for @batchRenameRetryFailed.
  ///
  /// In zh, this message translates to:
  /// **'重试失败项'**
  String get batchRenameRetryFailed;

  /// No description provided for @batchRenameSubmit.
  ///
  /// In zh, this message translates to:
  /// **'重命名 {count} 个'**
  String batchRenameSubmit(int count);

  /// No description provided for @batchRenameIntro.
  ///
  /// In zh, this message translates to:
  /// **'名称只改变显示标签；文件名保留录音 ID 前缀，以维持与设备录音的关联。'**
  String get batchRenameIntro;

  /// No description provided for @batchRenamePreviewTitle.
  ///
  /// In zh, this message translates to:
  /// **'逐项预览'**
  String get batchRenamePreviewTitle;

  /// No description provided for @selfTestTitle.
  ///
  /// In zh, this message translates to:
  /// **'试音自检'**
  String get selfTestTitle;

  /// No description provided for @selfTestExplainer.
  ///
  /// In zh, this message translates to:
  /// **'录 3 秒检查设备原始输入的电平，结果会保存为一条本地录音。电平不含声场处理：声场只影响虚拟麦克风输出。'**
  String get selfTestExplainer;

  /// No description provided for @selfTestLevelReadout.
  ///
  /// In zh, this message translates to:
  /// **'RMS {rms} dBFS · 峰值 {peak} dBFS'**
  String selfTestLevelReadout(String rms, String peak);

  /// No description provided for @selfTestResultReadout.
  ///
  /// In zh, this message translates to:
  /// **'实测 RMS {rms} dBFS · 峰值 {peak} dBFS'**
  String selfTestResultReadout(String rms, String peak);

  /// No description provided for @selfTestNoRecommendation.
  ///
  /// In zh, this message translates to:
  /// **'没有明确的声场建议，可按当前声场继续试听。'**
  String get selfTestNoRecommendation;

  /// No description provided for @selfTestRecommendation.
  ///
  /// In zh, this message translates to:
  /// **'参考建议：{profile}声场。{description}'**
  String selfTestRecommendation(String profile, String description);

  /// No description provided for @selfTestRecommendationNote.
  ///
  /// In zh, this message translates to:
  /// **'建议按本次实测电平给出，阈值仅作参考，不替代实际听感。'**
  String get selfTestRecommendationNote;

  /// No description provided for @selfTestApplyProfile.
  ///
  /// In zh, this message translates to:
  /// **'切换到推荐声场'**
  String get selfTestApplyProfile;

  /// No description provided for @selfTestAppliedProfile.
  ///
  /// In zh, this message translates to:
  /// **'已切换到「{profile}」声场'**
  String selfTestAppliedProfile(String profile);

  /// No description provided for @selfTestStart.
  ///
  /// In zh, this message translates to:
  /// **'开始试音'**
  String get selfTestStart;

  /// No description provided for @selfTestStatusReady.
  ///
  /// In zh, this message translates to:
  /// **'准备就绪'**
  String get selfTestStatusReady;

  /// No description provided for @selfTestStatusWaiting.
  ///
  /// In zh, this message translates to:
  /// **'等待设备声音…'**
  String get selfTestStatusWaiting;

  /// No description provided for @selfTestStatusMeasuring.
  ///
  /// In zh, this message translates to:
  /// **'正在测量 3 秒…'**
  String get selfTestStatusMeasuring;

  /// No description provided for @selfTestStatusStopping.
  ///
  /// In zh, this message translates to:
  /// **'正在结束试音录音…'**
  String get selfTestStatusStopping;

  /// No description provided for @selfTestVerdictOk.
  ///
  /// In zh, this message translates to:
  /// **'音量正常'**
  String get selfTestVerdictOk;

  /// No description provided for @selfTestVerdictTooQuiet.
  ///
  /// In zh, this message translates to:
  /// **'音量偏小：请靠近麦克风或提高说话音量'**
  String get selfTestVerdictTooQuiet;

  /// No description provided for @selfTestVerdictClipping.
  ///
  /// In zh, this message translates to:
  /// **'接近削波：请离远一点或降低音量'**
  String get selfTestVerdictClipping;

  /// No description provided for @selfTestVerdictCancelled.
  ///
  /// In zh, this message translates to:
  /// **'试音已取消'**
  String get selfTestVerdictCancelled;

  /// No description provided for @selfTestFailedRetry.
  ///
  /// In zh, this message translates to:
  /// **'试音失败，请重试'**
  String get selfTestFailedRetry;

  /// No description provided for @selfTestFailedStartRefused.
  ///
  /// In zh, this message translates to:
  /// **'未能开始：请确认设备已连接且当前没有录音'**
  String get selfTestFailedStartRefused;

  /// No description provided for @selfTestFailedStartTimeout.
  ///
  /// In zh, this message translates to:
  /// **'等待开始超时，请重试'**
  String get selfTestFailedStartTimeout;

  /// No description provided for @selfTestFailedNoSignal.
  ///
  /// In zh, this message translates to:
  /// **'没有收到设备声音：请确认设备正在录音'**
  String get selfTestFailedNoSignal;

  /// No description provided for @selfTestFailedInterrupted.
  ///
  /// In zh, this message translates to:
  /// **'录音被中断，请重试'**
  String get selfTestFailedInterrupted;

  /// No description provided for @selfTestFailedSuperseded.
  ///
  /// In zh, this message translates to:
  /// **'试音已被取消'**
  String get selfTestFailedSuperseded;

  /// No description provided for @selfTestFailedStopTimeout.
  ///
  /// In zh, this message translates to:
  /// **'结束录音超时，请在设备上停止录音'**
  String get selfTestFailedStopTimeout;

  /// No description provided for @selfTestFailedDisconnected.
  ///
  /// In zh, this message translates to:
  /// **'设备连接已断开，请重新连接后重试'**
  String get selfTestFailedDisconnected;

  /// No description provided for @transcribeConfirmTitle.
  ///
  /// In zh, this message translates to:
  /// **'重新转写？'**
  String get transcribeConfirmTitle;

  /// No description provided for @transcribeConfirmBody.
  ///
  /// In zh, this message translates to:
  /// **'将用新的转写结果覆盖现有文字稿。旧译文不会再显示（译文数据仍保留在本机）。'**
  String get transcribeConfirmBody;

  /// No description provided for @transcribeContinue.
  ///
  /// In zh, this message translates to:
  /// **'继续转写'**
  String get transcribeContinue;

  /// No description provided for @wavCleanupLoadFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法统计 WAV，请稍后重试'**
  String get wavCleanupLoadFailed;

  /// No description provided for @wavCleanupDeleteDialogTitle.
  ///
  /// In zh, this message translates to:
  /// **'删除这些 WAV？'**
  String get wavCleanupDeleteDialogTitle;

  /// No description provided for @wavCleanupDeleteDialogBody.
  ///
  /// In zh, this message translates to:
  /// **'将永久删除选中的 {count} 个 WAV（约 {size}），保留对应的 Opus 原始录音、转写、说话人姓名和翻译。之后播放会按需生成 Ogg，App 不会再自动为它生成 WAV（Opus 之后被替换时除外）。Opus 仅校验了大小与帧对齐，未验证能否解码；若 Opus 损坏，播放可能失败。此操作无法撤销。\n\n设备副本可能已被自动删除，本机 Opus 可能是唯一副本。'**
  String wavCleanupDeleteDialogBody(int count, String size);

  /// No description provided for @wavCleanupConfirm.
  ///
  /// In zh, this message translates to:
  /// **'清理'**
  String get wavCleanupConfirm;

  /// No description provided for @wavCleanupFailed.
  ///
  /// In zh, this message translates to:
  /// **'清理失败，请稍后重试'**
  String get wavCleanupFailed;

  /// No description provided for @wavCleanupNothingToClean.
  ///
  /// In zh, this message translates to:
  /// **'没有可清理的 WAV'**
  String get wavCleanupNothingToClean;

  /// No description provided for @wavCleanupOutcomeSuccess.
  ///
  /// In zh, this message translates to:
  /// **'已清理 {count} 个 WAV，释放 {size}'**
  String wavCleanupOutcomeSuccess(int count, String size);

  /// No description provided for @wavCleanupOutcomePartial.
  ///
  /// In zh, this message translates to:
  /// **'已清理 {deleted} 个 WAV，释放 {size}，{kept} 个已保留'**
  String wavCleanupOutcomePartial(int deleted, String size, int kept);

  /// No description provided for @wavCleanupRunHeadlinePartial.
  ///
  /// In zh, this message translates to:
  /// **'已清理 {deleted} 个 WAV，释放 {size}；{kept} 个已保留。'**
  String wavCleanupRunHeadlinePartial(int deleted, String size, int kept);

  /// No description provided for @wavCleanupNothingCleaned.
  ///
  /// In zh, this message translates to:
  /// **'没有清理任何 WAV。'**
  String get wavCleanupNothingCleaned;

  /// No description provided for @wavCleanupPartialDialogTitle.
  ///
  /// In zh, this message translates to:
  /// **'清理未完成文件？'**
  String get wavCleanupPartialDialogTitle;

  /// No description provided for @wavCleanupPartialDialogBody.
  ///
  /// In zh, this message translates to:
  /// **'将永久删除闲置超过 10 分钟的 .wav.part / .opus.part 临时文件（当前约 {count} 个，{size}）。\n\n不会删除 .opus.incomplete，也不会删除最终的 .wav / .opus / .opus.bin、转写、说话人姓名或设备端录音。实际清理数量以执行结果为准。'**
  String wavCleanupPartialDialogBody(int count, String size);

  /// No description provided for @wavCleanupPartialFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法清理未完成文件，请稍后重试'**
  String get wavCleanupPartialFailed;

  /// No description provided for @wavCleanupPartialSuccess.
  ///
  /// In zh, this message translates to:
  /// **'已清理 {count} 个，释放 {size}'**
  String wavCleanupPartialSuccess(int count, String size);

  /// No description provided for @wavCleanupPartialEmpty.
  ///
  /// In zh, this message translates to:
  /// **'没有可清理的未完成文件'**
  String get wavCleanupPartialEmpty;

  /// No description provided for @wavCleanupPartialNoneCleaned.
  ///
  /// In zh, this message translates to:
  /// **'未清理任何未完成文件'**
  String get wavCleanupPartialNoneCleaned;

  /// No description provided for @wavCleanupTitle.
  ///
  /// In zh, this message translates to:
  /// **'清理 WAV 副本'**
  String get wavCleanupTitle;

  /// No description provided for @wavCleanupIntro.
  ///
  /// In zh, this message translates to:
  /// **'同时存在 WAV 与其原始 Opus 时，可以删除体积更大的 WAV。Opus、转写和翻译会保留；只有唯一 Opus 且 WAV 头/大小完全匹配的录音才会列出。'**
  String get wavCleanupIntro;

  /// No description provided for @wavCleanupDeviceWarning.
  ///
  /// In zh, this message translates to:
  /// **'设备副本可能已被自动删除，本机 Opus 可能是唯一副本。'**
  String get wavCleanupDeviceWarning;

  /// No description provided for @wavCleanupLoadErrorHint.
  ///
  /// In zh, this message translates to:
  /// **'本地目录暂时不可用；上次清理结果（如有）仍保留，重新扫描后再试。'**
  String get wavCleanupLoadErrorHint;

  /// No description provided for @wavCleanupRescan.
  ///
  /// In zh, this message translates to:
  /// **'重新扫描'**
  String get wavCleanupRescan;

  /// No description provided for @wavCleanupLocalWavStats.
  ///
  /// In zh, this message translates to:
  /// **'本地 WAV {count} 个 · {size}'**
  String wavCleanupLocalWavStats(int count, String size);

  /// No description provided for @wavCleanupOpusStats.
  ///
  /// In zh, this message translates to:
  /// **'Opus {count} 个 · {size}'**
  String wavCleanupOpusStats(int count, String size);

  /// No description provided for @wavCleanupIncompleteOpusStats.
  ///
  /// In zh, this message translates to:
  /// **'未完成 .opus.incomplete {count} 个 · {size}'**
  String wavCleanupIncompleteOpusStats(int count, String size);

  /// No description provided for @wavCleanupIncompleteOpusStatsWithTotal.
  ///
  /// In zh, this message translates to:
  /// **'未完成 .opus.incomplete {count} 个 · {size} · 合计 {total}'**
  String wavCleanupIncompleteOpusStatsWithTotal(
    int count,
    String size,
    String total,
  );

  /// No description provided for @wavCleanupPartialWavStats.
  ///
  /// In zh, this message translates to:
  /// **'未完成 .wav.part {count} 个 · {size}'**
  String wavCleanupPartialWavStats(int count, String size);

  /// No description provided for @wavCleanupTotalStats.
  ///
  /// In zh, this message translates to:
  /// **'合计 {size}'**
  String wavCleanupTotalStats(String size);

  /// No description provided for @wavCleanupRawOpusStats.
  ///
  /// In zh, this message translates to:
  /// **'加密原始文件 .opus.bin {count} 个 · {size}（不计入合计）'**
  String wavCleanupRawOpusStats(int count, String size);

  /// No description provided for @wavCleanupReclaimableSummary.
  ///
  /// In zh, this message translates to:
  /// **'可清理 {count} 个 · 约 {size}'**
  String wavCleanupReclaimableSummary(int count, String size);

  /// No description provided for @wavCleanupScanNote.
  ///
  /// In zh, this message translates to:
  /// **'扫描结果；执行时会重新校验每个文件，不匹配的会保留。'**
  String get wavCleanupScanNote;

  /// No description provided for @wavCleanupSelectPrompt.
  ///
  /// In zh, this message translates to:
  /// **'勾选要清理的 WAV（默认不选）：'**
  String get wavCleanupSelectPrompt;

  /// No description provided for @wavCleanupSelectedTotal.
  ///
  /// In zh, this message translates to:
  /// **'已选 {count} 个 · 约 {size}'**
  String wavCleanupSelectedTotal(int count, String size);

  /// No description provided for @wavCleanupNoWav.
  ///
  /// In zh, this message translates to:
  /// **'本地没有 WAV 副本。'**
  String get wavCleanupNoWav;

  /// No description provided for @wavCleanupNothingCleanable.
  ///
  /// In zh, this message translates to:
  /// **'没有可清理的 WAV。只有同时存在唯一 Opus、WAV 头/大小匹配且未被录音或播放占用的录音才会列出；下方是跳过原因统计。'**
  String get wavCleanupNothingCleanable;

  /// No description provided for @wavCleanupClaimSkips.
  ///
  /// In zh, this message translates to:
  /// **'{count} 个 WAV 的设备端删除待确认，暂不清理。'**
  String wavCleanupClaimSkips(int count);

  /// No description provided for @wavCleanupOtherSkips.
  ///
  /// In zh, this message translates to:
  /// **'{count} 个 WAV 暂不清理（缺少唯一 Opus，或大小/头/时间不匹配）。'**
  String wavCleanupOtherSkips(int count);

  /// No description provided for @wavCleanupStalePartialsStats.
  ///
  /// In zh, this message translates to:
  /// **'未完成的 .wav.part / .opus.part {count} 个 · {size}（闲置超过 10 分钟）'**
  String wavCleanupStalePartialsStats(int count, String size);

  /// No description provided for @wavCleanupPartialsButton.
  ///
  /// In zh, this message translates to:
  /// **'清理未完成文件（.part）'**
  String get wavCleanupPartialsButton;

  /// No description provided for @wavCleanupPartialFailedCount.
  ///
  /// In zh, this message translates to:
  /// **'{count} 个文件未能删除'**
  String wavCleanupPartialFailedCount(int count);

  /// No description provided for @wavCleanupRunning.
  ///
  /// In zh, this message translates to:
  /// **'正在清理，请勿退出…'**
  String get wavCleanupRunning;

  /// No description provided for @wavCleanupDateUnknown.
  ///
  /// In zh, this message translates to:
  /// **'日期未知'**
  String get wavCleanupDateUnknown;

  /// No description provided for @deviceCommandBusy.
  ///
  /// In zh, this message translates to:
  /// **'正在处理设备指令，请稍候'**
  String get deviceCommandBusy;

  /// No description provided for @deviceDisconnectBlockedRecording.
  ///
  /// In zh, this message translates to:
  /// **'录音中不能断开连接'**
  String get deviceDisconnectBlockedRecording;

  /// No description provided for @deviceTakeOpenHint.
  ///
  /// In zh, this message translates to:
  /// **'设备可能仍在录音，请先结束录音'**
  String get deviceTakeOpenHint;

  /// No description provided for @deviceTakeUnknownHint.
  ///
  /// In zh, this message translates to:
  /// **'录音状态待确认；点「开始录音」会先检查设备是否仍在录音，或点「结束录音」收尾。'**
  String get deviceTakeUnknownHint;

  /// No description provided for @deviceBatteryReading.
  ///
  /// In zh, this message translates to:
  /// **'电量读取中…'**
  String get deviceBatteryReading;

  /// No description provided for @deviceSectionPairing.
  ///
  /// In zh, this message translates to:
  /// **'配对绑定'**
  String get deviceSectionPairing;

  /// No description provided for @deviceBound.
  ///
  /// In zh, this message translates to:
  /// **'已绑定'**
  String get deviceBound;

  /// No description provided for @deviceBind.
  ///
  /// In zh, this message translates to:
  /// **'绑定'**
  String get deviceBind;

  /// No description provided for @deviceBoundTooltip.
  ///
  /// In zh, this message translates to:
  /// **'当前设备已绑定'**
  String get deviceBoundTooltip;

  /// No description provided for @deviceUnboundTooltip.
  ///
  /// In zh, this message translates to:
  /// **'当前设备未绑定'**
  String get deviceUnboundTooltip;

  /// No description provided for @deviceSectionInfo.
  ///
  /// In zh, this message translates to:
  /// **'设备信息'**
  String get deviceSectionInfo;

  /// No description provided for @deviceInfoProduct.
  ///
  /// In zh, this message translates to:
  /// **'产品'**
  String get deviceInfoProduct;

  /// No description provided for @deviceInfoSerial.
  ///
  /// In zh, this message translates to:
  /// **'序列号'**
  String get deviceInfoSerial;

  /// No description provided for @deviceInfoFirmware.
  ///
  /// In zh, this message translates to:
  /// **'固件版本'**
  String get deviceInfoFirmware;

  /// No description provided for @deviceInfoStorage.
  ///
  /// In zh, this message translates to:
  /// **'存储'**
  String get deviceInfoStorage;

  /// No description provided for @deviceSectionDanger.
  ///
  /// In zh, this message translates to:
  /// **'危险操作'**
  String get deviceSectionDanger;

  /// No description provided for @deviceFactoryResetWarning.
  ///
  /// In zh, this message translates to:
  /// **'恢复出厂会清除设备设置；设备端录音不会自动备份，请先在「录音库」的设备端下载需要保留的录音。'**
  String get deviceFactoryResetWarning;

  /// No description provided for @deviceFactoryReset.
  ///
  /// In zh, this message translates to:
  /// **'恢复出厂设置'**
  String get deviceFactoryReset;

  /// No description provided for @deviceFactoryResetConfirmTitle.
  ///
  /// In zh, this message translates to:
  /// **'确定恢复出厂设置？'**
  String get deviceFactoryResetConfirmTitle;

  /// No description provided for @deviceFactoryResetConfirmBody1.
  ///
  /// In zh, this message translates to:
  /// **'将发送重置指令，设备将恢复默认设置。'**
  String get deviceFactoryResetConfirmBody1;

  /// No description provided for @deviceFactoryResetConfirmBody2.
  ///
  /// In zh, this message translates to:
  /// **'本操作不会自动备份设备端录音，请先在「录音库」的设备端下载需要保留的录音。'**
  String get deviceFactoryResetConfirmBody2;

  /// No description provided for @deviceFactoryResetConfirmAction.
  ///
  /// In zh, this message translates to:
  /// **'确认恢复出厂设置'**
  String get deviceFactoryResetConfirmAction;

  /// No description provided for @deviceRecordingActive.
  ///
  /// In zh, this message translates to:
  /// **'录音中…'**
  String get deviceRecordingActive;

  /// No description provided for @deviceSyncClock.
  ///
  /// In zh, this message translates to:
  /// **'同步设备时钟'**
  String get deviceSyncClock;

  /// No description provided for @deviceMicLabel.
  ///
  /// In zh, this message translates to:
  /// **'麦克风'**
  String get deviceMicLabel;

  /// No description provided for @deviceBoxLabel.
  ///
  /// In zh, this message translates to:
  /// **'充电盒'**
  String get deviceBoxLabel;

  /// No description provided for @deviceResetBlockedTransfer.
  ///
  /// In zh, this message translates to:
  /// **'正在传输录音，请稍候'**
  String get deviceResetBlockedTransfer;

  /// No description provided for @deviceResetBlockedProcessing.
  ///
  /// In zh, this message translates to:
  /// **'正在处理录音，请稍候'**
  String get deviceResetBlockedProcessing;

  /// No description provided for @deviceResetBlockedStarting.
  ///
  /// In zh, this message translates to:
  /// **'正在开始录音，请稍候'**
  String get deviceResetBlockedStarting;

  /// No description provided for @deviceResetBlockedSaving.
  ///
  /// In zh, this message translates to:
  /// **'正在保存录音，请稍候'**
  String get deviceResetBlockedSaving;

  /// No description provided for @deviceResetBlockedGeneric.
  ///
  /// In zh, this message translates to:
  /// **'当前无法恢复出厂设置'**
  String get deviceResetBlockedGeneric;

  /// No description provided for @devicePairBlockedRecording.
  ///
  /// In zh, this message translates to:
  /// **'录音中不能绑定或解绑，请先结束录音'**
  String get devicePairBlockedRecording;

  /// No description provided for @devicePairBlockedTakeUnknown.
  ///
  /// In zh, this message translates to:
  /// **'录音状态待确认，请先结束录音再绑定或解绑'**
  String get devicePairBlockedTakeUnknown;

  /// No description provided for @deviceConnectingDevice.
  ///
  /// In zh, this message translates to:
  /// **'正在连接设备…'**
  String get deviceConnectingDevice;

  /// No description provided for @deviceOfflineHint.
  ///
  /// In zh, this message translates to:
  /// **'设备已断开。点下方按钮扫描并重新连接。'**
  String get deviceOfflineHint;

  /// No description provided for @deviceScanning.
  ///
  /// In zh, this message translates to:
  /// **'正在扫描…'**
  String get deviceScanning;

  /// No description provided for @deviceReconnectBound.
  ///
  /// In zh, this message translates to:
  /// **'重新连接已绑定设备'**
  String get deviceReconnectBound;

  /// No description provided for @deviceScanAndConnect.
  ///
  /// In zh, this message translates to:
  /// **'扫描并连接'**
  String get deviceScanAndConnect;

  /// No description provided for @deviceBoundOnDevice.
  ///
  /// In zh, this message translates to:
  /// **'设备端已绑定'**
  String get deviceBoundOnDevice;

  /// No description provided for @deviceNoDeviceTitle.
  ///
  /// In zh, this message translates to:
  /// **'尚未连接设备'**
  String get deviceNoDeviceTitle;

  /// No description provided for @deviceScanHint.
  ///
  /// In zh, this message translates to:
  /// **'扫描附近的 soundcore Work（D3200）并连接。'**
  String get deviceScanHint;

  /// No description provided for @deviceOfflineSemantics.
  ///
  /// In zh, this message translates to:
  /// **'设备离线，蓝牙连接已断开'**
  String get deviceOfflineSemantics;

  /// No description provided for @onboardTipRecordBody.
  ///
  /// In zh, this message translates to:
  /// **'按下按键开始录音\n再次按下即可结束'**
  String get onboardTipRecordBody;

  /// No description provided for @onboardTipWearTitle.
  ///
  /// In zh, this message translates to:
  /// **'佩戴麦克风'**
  String get onboardTipWearTitle;

  /// No description provided for @onboardTipWearBody.
  ///
  /// In zh, this message translates to:
  /// **'推开磁吸垫片\n夹在衣物边缘'**
  String get onboardTipWearBody;

  /// No description provided for @onboardNext.
  ///
  /// In zh, this message translates to:
  /// **'下一步'**
  String get onboardNext;

  /// Title of the final onboarding tip slide about downloading device recordings (plural); distinct from the single-file download action detailDownloadRecording.
  ///
  /// In zh, this message translates to:
  /// **'下载录音'**
  String get onboardTipSyncTitle;

  /// No description provided for @onboardTipSyncBody.
  ///
  /// In zh, this message translates to:
  /// **'在设置中开启自动传输，可下载设备上的录音'**
  String get onboardTipSyncBody;

  /// No description provided for @onboardGotIt.
  ///
  /// In zh, this message translates to:
  /// **'我知道了'**
  String get onboardGotIt;

  /// No description provided for @onboardCloseGuide.
  ///
  /// In zh, this message translates to:
  /// **'关闭引导'**
  String get onboardCloseGuide;

  /// No description provided for @onboardConnectSuccess.
  ///
  /// In zh, this message translates to:
  /// **'连接成功'**
  String get onboardConnectSuccess;

  /// No description provided for @onboardConnectLost.
  ///
  /// In zh, this message translates to:
  /// **'连接已断开'**
  String get onboardConnectLost;

  /// No description provided for @onboardConnectLostBody.
  ///
  /// In zh, this message translates to:
  /// **'设备连接已断开，请关闭后重新扫描并连接。'**
  String get onboardConnectLostBody;

  /// No description provided for @onboardConnectFailedDetails.
  ///
  /// In zh, this message translates to:
  /// **'连接失败详情'**
  String get onboardConnectFailedDetails;

  /// No description provided for @scanGuideTitle.
  ///
  /// In zh, this message translates to:
  /// **'将麦克风放入充电盒'**
  String get scanGuideTitle;

  /// No description provided for @scanGuideBody.
  ///
  /// In zh, this message translates to:
  /// **'短按充电盒下方按钮完成连接'**
  String get scanGuideBody;

  /// No description provided for @scanWaitingBroadcast.
  ///
  /// In zh, this message translates to:
  /// **'正在等待设备广播…'**
  String get scanWaitingBroadcast;

  /// No description provided for @scanAdsSeen.
  ///
  /// In zh, this message translates to:
  /// **'已见 {count} 台 BLE 设备，无匹配 D3200 — 请重启录音豆后重试'**
  String scanAdsSeen(int count);

  /// No description provided for @scanFoundDevices.
  ///
  /// In zh, this message translates to:
  /// **'发现设备，点选连接'**
  String get scanFoundDevices;

  /// No description provided for @scanScanningMore.
  ///
  /// In zh, this message translates to:
  /// **'继续扫描中…'**
  String get scanScanningMore;

  /// No description provided for @scanConnectingPill.
  ///
  /// In zh, this message translates to:
  /// **'连接中'**
  String get scanConnectingPill;

  /// No description provided for @scanDeviceMacTail.
  ///
  /// In zh, this message translates to:
  /// **'MAC 尾号 {tail}'**
  String scanDeviceMacTail(String tail);

  /// No description provided for @scanDeviceIdTail.
  ///
  /// In zh, this message translates to:
  /// **'ID 尾号 {tail}'**
  String scanDeviceIdTail(String tail);

  /// No description provided for @scanStatusBound.
  ///
  /// In zh, this message translates to:
  /// **'本机已绑定'**
  String get scanStatusBound;

  /// No description provided for @scanStatusUnpaired.
  ///
  /// In zh, this message translates to:
  /// **'未配对'**
  String get scanStatusUnpaired;

  /// No description provided for @scanStatusBoundElsewhere.
  ///
  /// In zh, this message translates to:
  /// **'已被其他设备绑定'**
  String get scanStatusBoundElsewhere;

  /// No description provided for @scanBoundElsewhereTitle.
  ///
  /// In zh, this message translates to:
  /// **'该设备已被其他设备绑定'**
  String get scanBoundElsewhereTitle;

  /// No description provided for @scanBoundElsewhereBody.
  ///
  /// In zh, this message translates to:
  /// **'「{name}」（{tail}）已被其他设备绑定，可能属于他人。继续连接会尝试将其绑定到本机。'**
  String scanBoundElsewhereBody(String name, String tail);

  /// No description provided for @scanBoundElsewhereConfirm.
  ///
  /// In zh, this message translates to:
  /// **'继续连接'**
  String get scanBoundElsewhereConfirm;

  /// No description provided for @scanUnknownDeviceName.
  ///
  /// In zh, this message translates to:
  /// **'未知 BLE 设备'**
  String get scanUnknownDeviceName;

  /// No description provided for @settingsPageTitle.
  ///
  /// In zh, this message translates to:
  /// **'偏好设置'**
  String get settingsPageTitle;

  /// No description provided for @settingsCategoryGeneral.
  ///
  /// In zh, this message translates to:
  /// **'通用'**
  String get settingsCategoryGeneral;

  /// No description provided for @settingsCategoryAudioDevice.
  ///
  /// In zh, this message translates to:
  /// **'音频与设备'**
  String get settingsCategoryAudioDevice;

  /// No description provided for @settingsCategorySpeech.
  ///
  /// In zh, this message translates to:
  /// **'语音'**
  String get settingsCategorySpeech;

  /// No description provided for @settingsCategoryStorageDiagnostics.
  ///
  /// In zh, this message translates to:
  /// **'存储与诊断'**
  String get settingsCategoryStorageDiagnostics;

  /// No description provided for @settingsThemeTitle.
  ///
  /// In zh, this message translates to:
  /// **'外观主题'**
  String get settingsThemeTitle;

  /// No description provided for @settingsThemeSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'「跟随系统」会随 macOS 的浅色或深色外观即时切换。'**
  String get settingsThemeSubtitle;

  /// No description provided for @settingsThemeSystem.
  ///
  /// In zh, this message translates to:
  /// **'跟随系统'**
  String get settingsThemeSystem;

  /// No description provided for @settingsThemeLight.
  ///
  /// In zh, this message translates to:
  /// **'浅色'**
  String get settingsThemeLight;

  /// No description provided for @settingsThemeDark.
  ///
  /// In zh, this message translates to:
  /// **'深色'**
  String get settingsThemeDark;

  /// No description provided for @settingsSectionGeneral.
  ///
  /// In zh, this message translates to:
  /// **'通用'**
  String get settingsSectionGeneral;

  /// No description provided for @settingsSectionTransfer.
  ///
  /// In zh, this message translates to:
  /// **'传输'**
  String get settingsSectionTransfer;

  /// No description provided for @settingsAutoTransferTitle.
  ///
  /// In zh, this message translates to:
  /// **'自动传输'**
  String get settingsAutoTransferTitle;

  /// No description provided for @settingsAutoTransferSubtitleActive.
  ///
  /// In zh, this message translates to:
  /// **'正在传输设备端未导出录音…'**
  String get settingsAutoTransferSubtitleActive;

  /// No description provided for @settingsAutoTransferSubtitleIdle.
  ///
  /// In zh, this message translates to:
  /// **'自动下载设备上的历史录音'**
  String get settingsAutoTransferSubtitleIdle;

  /// No description provided for @settingsSectionAudioProfile.
  ///
  /// In zh, this message translates to:
  /// **'录音声场'**
  String get settingsSectionAudioProfile;

  /// No description provided for @settingsAudioProfileNote.
  ///
  /// In zh, this message translates to:
  /// **'只影响虚拟麦克风输出，不改变设备内的原始录音。'**
  String get settingsAudioProfileNote;

  /// No description provided for @settingsSectionRetention.
  ///
  /// In zh, this message translates to:
  /// **'录音存储与保留'**
  String get settingsSectionRetention;

  /// No description provided for @settingsAutoDeleteTitle.
  ///
  /// In zh, this message translates to:
  /// **'用完自动清理设备录音'**
  String get settingsAutoDeleteTitle;

  /// No description provided for @settingsAutoDeleteSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'由本 App 开始并正常结束的录音，在 Mac 本地副本校验完整后会自动从设备删除；设备按键开始、暂停过或断连过的录音会保留，Mac 副本和文字稿不受影响。'**
  String get settingsAutoDeleteSubtitle;

  /// No description provided for @settingsAutoWavTitle.
  ///
  /// In zh, this message translates to:
  /// **'额外保存 WAV 副本'**
  String get settingsAutoWavTitle;

  /// No description provided for @settingsAutoWavSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'开启后，新录音会额外保存一份 48 kHz WAV（约 5.76 MB/分钟），占用更多存储空间。'**
  String get settingsAutoWavSubtitle;

  /// No description provided for @settingsSectionAsr.
  ///
  /// In zh, this message translates to:
  /// **'语音转文字'**
  String get settingsSectionAsr;

  /// No description provided for @settingsLocalStorageTitle.
  ///
  /// In zh, this message translates to:
  /// **'本地录音目录'**
  String get settingsLocalStorageTitle;

  /// No description provided for @settingsLocalStorageSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'已导出的录音保存在本机；当新录音与旧录音编号重复时，被移出的旧文件会存放在隔离目录。'**
  String get settingsLocalStorageSubtitle;

  /// No description provided for @settingsOpenExportsAction.
  ///
  /// In zh, this message translates to:
  /// **'打开目录'**
  String get settingsOpenExportsAction;

  /// No description provided for @settingsExportsMissing.
  ///
  /// In zh, this message translates to:
  /// **'本地录音目录还不存在'**
  String get settingsExportsMissing;

  /// No description provided for @settingsExportsOpenFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法打开本地录音目录'**
  String get settingsExportsOpenFailed;

  /// No description provided for @settingsSectionAudioPipeline.
  ///
  /// In zh, this message translates to:
  /// **'音频链路'**
  String get settingsSectionAudioPipeline;

  /// No description provided for @settingsAudioPipelineMicLabel.
  ///
  /// In zh, this message translates to:
  /// **'虚拟麦克风'**
  String get settingsAudioPipelineMicLabel;

  /// No description provided for @settingsAudioPipelineFormatLabel.
  ///
  /// In zh, this message translates to:
  /// **'格式'**
  String get settingsAudioPipelineFormatLabel;

  /// No description provided for @settingsAudioPipelineFormatValue.
  ///
  /// In zh, this message translates to:
  /// **'48 kHz / PCM16 / 单声道'**
  String get settingsAudioPipelineFormatValue;

  /// No description provided for @settingsAudioPipelineTargetLabel.
  ///
  /// In zh, this message translates to:
  /// **'目标设备'**
  String get settingsAudioPipelineTargetLabel;

  /// No description provided for @settingsSectionDiagnostics.
  ///
  /// In zh, this message translates to:
  /// **'音频桥接与诊断'**
  String get settingsSectionDiagnostics;

  /// No description provided for @settingsSectionNotifications.
  ///
  /// In zh, this message translates to:
  /// **'提醒'**
  String get settingsSectionNotifications;

  /// No description provided for @settingsSectionStartup.
  ///
  /// In zh, this message translates to:
  /// **'启动与窗口'**
  String get settingsSectionStartup;

  /// No description provided for @settingsSaveWriteFailed.
  ///
  /// In zh, this message translates to:
  /// **'保存失败：无法写入设置'**
  String get settingsSaveWriteFailed;

  /// No description provided for @settingsWifiJoinModeTitle.
  ///
  /// In zh, this message translates to:
  /// **'加入设备热点的方式'**
  String get settingsWifiJoinModeTitle;

  /// No description provided for @settingsWifiJoinModeAuto.
  ///
  /// In zh, this message translates to:
  /// **'自动（推荐）'**
  String get settingsWifiJoinModeAuto;

  /// No description provided for @settingsWifiJoinModeManual.
  ///
  /// In zh, this message translates to:
  /// **'手动'**
  String get settingsWifiJoinModeManual;

  /// No description provided for @settingsWifiCapabilityNamed.
  ///
  /// In zh, this message translates to:
  /// **'当前网络名可读，导出后会切回该网络。'**
  String get settingsWifiCapabilityNamed;

  /// No description provided for @settingsWifiCapabilityUnnamed.
  ///
  /// In zh, this message translates to:
  /// **'读不到当前网络名：导出后会断开热点并由系统自动回连。'**
  String get settingsWifiCapabilityUnnamed;

  /// No description provided for @settingsWifiCapabilityNotAssociated.
  ///
  /// In zh, this message translates to:
  /// **'当前未连接 Wi‑Fi：导出后会断开热点。'**
  String get settingsWifiCapabilityNotAssociated;

  /// No description provided for @settingsWifiCapabilityOff.
  ///
  /// In zh, this message translates to:
  /// **'Wi‑Fi 未打开，自动连接前需要先打开。'**
  String get settingsWifiCapabilityOff;

  /// No description provided for @settingsWifiCapabilityUnknown.
  ///
  /// In zh, this message translates to:
  /// **'无法检测当前 Wi‑Fi 状态；导出时不会自动连接，请手动加入设备热点。'**
  String get settingsWifiCapabilityUnknown;

  /// No description provided for @connectionAutoRestoreGuardTitle.
  ///
  /// In zh, this message translates to:
  /// **'防止蓝牙耳机抢走麦克风'**
  String get connectionAutoRestoreGuardTitle;

  /// No description provided for @connectionAutoRestoreGuardSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'默认关闭：即默认输入守护（自动切回默认输入）。仅当你原本使用 {device} 作为默认输入，且因蓝牙耳机戴上或摘下被系统切走时，尝试自动切回；手动切换输入时通常不会自动切回，实际表现取决于系统如何触发切换。'**
  String connectionAutoRestoreGuardSubtitle(String device);

  /// No description provided for @connectionBluetoothConnectedRecording.
  ///
  /// In zh, this message translates to:
  /// **'已连接 · 录音中'**
  String get connectionBluetoothConnectedRecording;

  /// No description provided for @connectionBluetoothBoundNotConnected.
  ///
  /// In zh, this message translates to:
  /// **'已绑定，未连接'**
  String get connectionBluetoothBoundNotConnected;

  /// No description provided for @connectionStatusNotChecked.
  ///
  /// In zh, this message translates to:
  /// **'未检测'**
  String get connectionStatusNotChecked;

  /// No description provided for @connectionDriverNotInstalled.
  ///
  /// In zh, this message translates to:
  /// **'未安装'**
  String get connectionDriverNotInstalled;

  /// No description provided for @connectionDriverInstalledUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'已安装，设备不可用'**
  String get connectionDriverInstalledUnavailable;

  /// No description provided for @connectionDriverInstalled.
  ///
  /// In zh, this message translates to:
  /// **'D3200Mic.driver 已安装'**
  String get connectionDriverInstalled;

  /// No description provided for @connectionSystemInputOtherDevice.
  ///
  /// In zh, this message translates to:
  /// **'其他设备（不是 {device}）'**
  String connectionSystemInputOtherDevice(String device);

  /// No description provided for @connectionSystemInputNamedDevice.
  ///
  /// In zh, this message translates to:
  /// **'{name}（不是 {device}）'**
  String connectionSystemInputNamedDevice(String name, String device);

  /// No description provided for @connectionSystemInputUnreadable.
  ///
  /// In zh, this message translates to:
  /// **'无法读取系统默认输入'**
  String get connectionSystemInputUnreadable;

  /// No description provided for @connectionDefaultInputSetToast.
  ///
  /// In zh, this message translates to:
  /// **'已设为默认输入：{device}'**
  String connectionDefaultInputSetToast(String device);

  /// No description provided for @connectionDefaultInputSwitchFailedToast.
  ///
  /// In zh, this message translates to:
  /// **'未能自动切换，已尝试打开系统设置；若系统设置未打开，请手动打开「系统设置 → 声音 → 输入」选择 {device}。'**
  String connectionDefaultInputSwitchFailedToast(String device);

  /// No description provided for @connectionBluetoothDeviceLabel.
  ///
  /// In zh, this message translates to:
  /// **'蓝牙设备'**
  String get connectionBluetoothDeviceLabel;

  /// No description provided for @connectionDriverLabel.
  ///
  /// In zh, this message translates to:
  /// **'驱动'**
  String get connectionDriverLabel;

  /// No description provided for @connectionSystemInputLabel.
  ///
  /// In zh, this message translates to:
  /// **'系统输入'**
  String get connectionSystemInputLabel;

  /// No description provided for @notifyMasterTitle.
  ///
  /// In zh, this message translates to:
  /// **'启用提醒'**
  String get notifyMasterTitle;

  /// No description provided for @notifyMasterSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'总开关：关闭后不再显示应用内提醒与提示音；各类提醒保留各自设置。'**
  String get notifyMasterSubtitle;

  /// No description provided for @notifyRecordingInterruptedTitle.
  ///
  /// In zh, this message translates to:
  /// **'录音意外中断'**
  String get notifyRecordingInterruptedTitle;

  /// No description provided for @notifyRecordingInterruptedSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'设备连接中断、录音意外结束时提示。'**
  String get notifyRecordingInterruptedSubtitle;

  /// No description provided for @notifyLowBatteryTitle.
  ///
  /// In zh, this message translates to:
  /// **'设备电量低'**
  String get notifyLowBatteryTitle;

  /// No description provided for @notifyLowBatterySubtitle.
  ///
  /// In zh, this message translates to:
  /// **'设备电量不足、可能中断录音时提示。'**
  String get notifyLowBatterySubtitle;

  /// No description provided for @notifyBridgeUnhealthyTitle.
  ///
  /// In zh, this message translates to:
  /// **'桥接未就绪'**
  String get notifyBridgeUnhealthyTitle;

  /// No description provided for @notifyBridgeUnhealthySubtitle.
  ///
  /// In zh, this message translates to:
  /// **'虚拟麦克风暂时无法送出声音时提示。'**
  String get notifyBridgeUnhealthySubtitle;

  /// No description provided for @notifyTranscriptionDoneTitle.
  ///
  /// In zh, this message translates to:
  /// **'后台转写完成'**
  String get notifyTranscriptionDoneTitle;

  /// No description provided for @notifyTranscriptionDoneSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'后台转写完成且超过 30 秒时提醒，避免打断当前操作。'**
  String get notifyTranscriptionDoneSubtitle;

  /// No description provided for @notifyInputGuardPausedTitle.
  ///
  /// In zh, this message translates to:
  /// **'自动切回暂停'**
  String get notifyInputGuardPausedTitle;

  /// No description provided for @notifyInputGuardPausedSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'「防止蓝牙耳机抢走麦克风」连续触发后暂停时提示。'**
  String get notifyInputGuardPausedSubtitle;

  /// No description provided for @notifyAlertSoundTitle.
  ///
  /// In zh, this message translates to:
  /// **'提示音'**
  String get notifyAlertSoundTitle;

  /// No description provided for @notifyAlertSoundSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'应用内提醒出现时播放系统提示音。'**
  String get notifyAlertSoundSubtitle;

  /// No description provided for @startupOpenLoginItemsFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法打开登录项设置，请手动打开「系统设置 → 通用 → 登录项」。'**
  String get startupOpenLoginItemsFailed;

  /// No description provided for @startupLoginItemBusy.
  ///
  /// In zh, this message translates to:
  /// **'正在处理登录项状态…'**
  String get startupLoginItemBusy;

  /// No description provided for @startupLoginItemLoading.
  ///
  /// In zh, this message translates to:
  /// **'正在读取登录项状态…'**
  String get startupLoginItemLoading;

  /// No description provided for @startupLaunchAtLoginTitle.
  ///
  /// In zh, this message translates to:
  /// **'登录时自动启动'**
  String get startupLaunchAtLoginTitle;

  /// No description provided for @startupLaunchAtLoginSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'登录 macOS 后自动在菜单栏启动（使用系统登录项）。'**
  String get startupLaunchAtLoginSubtitle;

  /// No description provided for @startupLoginItemApprovalHint.
  ///
  /// In zh, this message translates to:
  /// **'系统已登记，但还需要允许本 App。请打开登录项设置并开启本 App。'**
  String get startupLoginItemApprovalHint;

  /// No description provided for @startupOpenLoginItems.
  ///
  /// In zh, this message translates to:
  /// **'打开登录项设置'**
  String get startupOpenLoginItems;

  /// No description provided for @startupSilentStartTitle.
  ///
  /// In zh, this message translates to:
  /// **'静默启动'**
  String get startupSilentStartTitle;

  /// No description provided for @startupSilentStartSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'启动后只显示菜单栏图标，不自动打开主窗口。仍可从菜单栏打开工作台。'**
  String get startupSilentStartSubtitle;

  /// No description provided for @startupHideOnCloseTitle.
  ///
  /// In zh, this message translates to:
  /// **'关闭窗口时隐藏到菜单栏'**
  String get startupHideOnCloseTitle;

  /// No description provided for @startupHideOnCloseSubtitleOn.
  ///
  /// In zh, this message translates to:
  /// **'点关闭按钮时隐藏主窗口，App 和菜单栏图标继续运行。'**
  String get startupHideOnCloseSubtitleOn;

  /// No description provided for @startupHideOnCloseSubtitleOff.
  ///
  /// In zh, this message translates to:
  /// **'点关闭按钮时退出 App。录音中会先安全结束本次录音，不会截断设备文件。'**
  String get startupHideOnCloseSubtitleOff;

  /// No description provided for @bridgeLogOpenFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法打开桥接日志'**
  String get bridgeLogOpenFailed;

  /// No description provided for @bridgeLogEmpty.
  ///
  /// In zh, this message translates to:
  /// **'桥接日志为空'**
  String get bridgeLogEmpty;

  /// No description provided for @bridgeLogCopiedTail.
  ///
  /// In zh, this message translates to:
  /// **'已复制最近 {lines} 行'**
  String bridgeLogCopiedTail(int lines);

  /// No description provided for @bridgeLogReadFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法读取桥接日志'**
  String get bridgeLogReadFailed;

  /// No description provided for @bridgeLogTitle.
  ///
  /// In zh, this message translates to:
  /// **'桥接日志'**
  String get bridgeLogTitle;

  /// No description provided for @bridgeLogSubtitleExists.
  ///
  /// In zh, this message translates to:
  /// **'排查 soundcore Work 没有声音、音频桥接重启等问题'**
  String get bridgeLogSubtitleExists;

  /// No description provided for @bridgeLogSubtitleMissing.
  ///
  /// In zh, this message translates to:
  /// **'还没有日志；音频桥接启动后会自动生成'**
  String get bridgeLogSubtitleMissing;

  /// No description provided for @bridgeLogCopyTail.
  ///
  /// In zh, this message translates to:
  /// **'复制最近 50 行'**
  String get bridgeLogCopyTail;

  /// No description provided for @bridgeLogOpen.
  ///
  /// In zh, this message translates to:
  /// **'打开'**
  String get bridgeLogOpen;

  /// No description provided for @bridgeMonitorIdleSleepTitle.
  ///
  /// In zh, this message translates to:
  /// **'空闲时暂停音频监听'**
  String get bridgeMonitorIdleSleepTitle;

  /// No description provided for @bridgeMonitorIdleSleepSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'空闲时暂停后台音频监听，通常可让菜单栏的麦克风指示灯熄灭；极少数情况下开始录音会短暂延迟，等待监听恢复。下次音频桥接启动后生效。'**
  String get bridgeMonitorIdleSleepSubtitle;

  /// No description provided for @settingsDiagnosticsExportSuccess.
  ///
  /// In zh, this message translates to:
  /// **'已导出诊断包：{name}（{bytes} 字节，已脱敏）'**
  String settingsDiagnosticsExportSuccess(String name, int bytes);

  /// No description provided for @settingsDiagnosticsExportFailed.
  ///
  /// In zh, this message translates to:
  /// **'导出失败：无法写入诊断包。请检查目标文件夹的写入权限，或重新选择文件夹后重试。'**
  String get settingsDiagnosticsExportFailed;

  /// No description provided for @settingsQuarantineMissing.
  ///
  /// In zh, this message translates to:
  /// **'尚未创建隔离目录：当新录音与已有录音编号重复、需要隔离旧文件时才会创建。'**
  String get settingsQuarantineMissing;

  /// No description provided for @settingsQuarantineOpenFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法打开隔离目录。请稍后重试，或在 Finder 中查看导出目录下的 .quarantine 文件夹。'**
  String get settingsQuarantineOpenFailed;

  /// No description provided for @settingsDiagnosticsExportAction.
  ///
  /// In zh, this message translates to:
  /// **'导出…'**
  String get settingsDiagnosticsExportAction;

  /// No description provided for @settingsDiagnosticsBundleTitle.
  ///
  /// In zh, this message translates to:
  /// **'故障诊断包'**
  String get settingsDiagnosticsBundleTitle;

  /// No description provided for @settingsDiagnosticsBundleSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'导出已脱敏的诊断信息，便于排查音频、连接或转写问题。'**
  String get settingsDiagnosticsBundleSubtitle;

  /// No description provided for @settingsOpenQuarantineAction.
  ///
  /// In zh, this message translates to:
  /// **'隔离目录'**
  String get settingsOpenQuarantineAction;

  /// No description provided for @settingsDeviceRecheckAction.
  ///
  /// In zh, this message translates to:
  /// **'重新校验并删除设备副本'**
  String get settingsDeviceRecheckAction;

  /// No description provided for @settingsDeviceCleanupTitle.
  ///
  /// In zh, this message translates to:
  /// **'清理设备残留录音'**
  String get settingsDeviceCleanupTitle;

  /// No description provided for @settingsDeviceCleanupSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'列出仍留在设备上的录音副本，重新校验后可逐条删除；Mac 本地副本会保留。'**
  String get settingsDeviceCleanupSubtitle;

  /// No description provided for @settingsDeviceCleanupAction.
  ///
  /// In zh, this message translates to:
  /// **'清理…'**
  String get settingsDeviceCleanupAction;

  /// No description provided for @settingsDeviceRecheckReasonLocalIncomplete.
  ///
  /// In zh, this message translates to:
  /// **'本地副本尚未确认完整'**
  String get settingsDeviceRecheckReasonLocalIncomplete;

  /// No description provided for @settingsDeviceRecheckReasonManifestPending.
  ///
  /// In zh, this message translates to:
  /// **'设备清单中尚未列出该设备副本'**
  String get settingsDeviceRecheckReasonManifestPending;

  /// No description provided for @settingsDeviceRecheckReasonManifestStale.
  ///
  /// In zh, this message translates to:
  /// **'设备副本在结束录音后发生变化'**
  String get settingsDeviceRecheckReasonManifestStale;

  /// No description provided for @settingsDeviceRecheckReasonDeviceBusy.
  ///
  /// In zh, this message translates to:
  /// **'设备当前忙碌或在录音'**
  String get settingsDeviceRecheckReasonDeviceBusy;

  /// No description provided for @settingsDeviceRecheckReasonAwaitingConfirmation.
  ///
  /// In zh, this message translates to:
  /// **'设备尚未确认删除结果'**
  String get settingsDeviceRecheckReasonAwaitingConfirmation;

  /// No description provided for @settingsDeviceRecheckReasonPausedTake.
  ///
  /// In zh, this message translates to:
  /// **'本次录音包含暂停'**
  String get settingsDeviceRecheckReasonPausedTake;

  /// No description provided for @settingsDeviceRecheckReasonInterruptedTake.
  ///
  /// In zh, this message translates to:
  /// **'录音过程中连接中断'**
  String get settingsDeviceRecheckReasonInterruptedTake;

  /// No description provided for @settingsDeviceRecheckReasonDeviceKeyTake.
  ///
  /// In zh, this message translates to:
  /// **'不是由本 App 结束的录音'**
  String get settingsDeviceRecheckReasonDeviceKeyTake;

  /// No description provided for @settingsDeviceRecheckReasonManifestMismatch.
  ///
  /// In zh, this message translates to:
  /// **'设备副本与本地副本不一致'**
  String get settingsDeviceRecheckReasonManifestMismatch;

  /// No description provided for @settingsDeviceRecheckReasonAckRejected.
  ///
  /// In zh, this message translates to:
  /// **'设备拒绝了删除请求'**
  String get settingsDeviceRecheckReasonAckRejected;

  /// No description provided for @settingsDeviceRecheckReasonStillPresent.
  ///
  /// In zh, this message translates to:
  /// **'设备上仍有该设备副本'**
  String get settingsDeviceRecheckReasonStillPresent;

  /// No description provided for @settingsDeviceRecheckReasonSupersededByNewTake.
  ///
  /// In zh, this message translates to:
  /// **'已开始新录音，上一条不再删除'**
  String get settingsDeviceRecheckReasonSupersededByNewTake;

  /// No description provided for @settingsDeviceRecheckReasonFileIdReused.
  ///
  /// In zh, this message translates to:
  /// **'设备副本编号发生变化'**
  String get settingsDeviceRecheckReasonFileIdReused;

  /// No description provided for @settingsDeviceRecheckReasonAutoDeleteDisabled.
  ///
  /// In zh, this message translates to:
  /// **'未开启「用完自动清理设备录音」'**
  String get settingsDeviceRecheckReasonAutoDeleteDisabled;

  /// No description provided for @settingsDeviceRecheckReasonListTimeout.
  ///
  /// In zh, this message translates to:
  /// **'读取设备清单超时'**
  String get settingsDeviceRecheckReasonListTimeout;

  /// No description provided for @settingsDeviceRecheckReasonDisconnected.
  ///
  /// In zh, this message translates to:
  /// **'设备连接已断开'**
  String get settingsDeviceRecheckReasonDisconnected;

  /// No description provided for @settingsDeviceRecheckReasonConfirmed.
  ///
  /// In zh, this message translates to:
  /// **'删除未完成'**
  String get settingsDeviceRecheckReasonConfirmed;

  /// No description provided for @settingsDeviceRecheckReasonUnknown.
  ///
  /// In zh, this message translates to:
  /// **'当前条件不满足'**
  String get settingsDeviceRecheckReasonUnknown;

  /// No description provided for @settingsDeviceRecheckStatusPendingLocalConfirmed.
  ///
  /// In zh, this message translates to:
  /// **'本地实时副本已收全 · 设备副本待删除'**
  String get settingsDeviceRecheckStatusPendingLocalConfirmed;

  /// No description provided for @settingsDeviceRecheckStatusPending.
  ///
  /// In zh, this message translates to:
  /// **'设备副本待删除'**
  String get settingsDeviceRecheckStatusPending;

  /// No description provided for @settingsDeviceRecheckStatusDeletedLocalConfirmed.
  ///
  /// In zh, this message translates to:
  /// **'本地副本已确认 · 设备副本已删除'**
  String get settingsDeviceRecheckStatusDeletedLocalConfirmed;

  /// No description provided for @settingsDeviceRecheckStatusDeleted.
  ///
  /// In zh, this message translates to:
  /// **'设备副本已删除'**
  String get settingsDeviceRecheckStatusDeleted;

  /// No description provided for @settingsDeviceRecheckStatusUnknown.
  ///
  /// In zh, this message translates to:
  /// **'删除状态未知 · 设备副本可能仍在'**
  String get settingsDeviceRecheckStatusUnknown;

  /// No description provided for @settingsDeviceRecheckStatusKeptLocalIncomplete.
  ///
  /// In zh, this message translates to:
  /// **'本地副本未确认 · 设备副本已保留'**
  String get settingsDeviceRecheckStatusKeptLocalIncomplete;

  /// No description provided for @settingsDeviceRecheckStatusKeptManifestMismatch.
  ///
  /// In zh, this message translates to:
  /// **'本地副本已确认 · 设备副本与本地不一致，已保留'**
  String get settingsDeviceRecheckStatusKeptManifestMismatch;

  /// No description provided for @settingsDeviceRecheckStatusKeptManifestStale.
  ///
  /// In zh, this message translates to:
  /// **'设备副本在结束录音后发生变化 · 已保留'**
  String get settingsDeviceRecheckStatusKeptManifestStale;

  /// No description provided for @settingsDeviceRecheckStatusKeptPausedTake.
  ///
  /// In zh, this message translates to:
  /// **'本次录音包含暂停 · 设备副本已保留'**
  String get settingsDeviceRecheckStatusKeptPausedTake;

  /// No description provided for @settingsDeviceRecheckStatusKeptInterruptedTake.
  ///
  /// In zh, this message translates to:
  /// **'录音过程中连接中断 · 设备副本已保留'**
  String get settingsDeviceRecheckStatusKeptInterruptedTake;

  /// No description provided for @settingsDeviceRecheckStatusKeptDeviceKeyTake.
  ///
  /// In zh, this message translates to:
  /// **'不是由本 App 结束的录音 · 设备副本已保留'**
  String get settingsDeviceRecheckStatusKeptDeviceKeyTake;

  /// No description provided for @settingsDeviceRecheckStatusKeptAutoDeleteDisabled.
  ///
  /// In zh, this message translates to:
  /// **'未开启自动清理 · 设备副本已保留'**
  String get settingsDeviceRecheckStatusKeptAutoDeleteDisabled;

  /// No description provided for @settingsDeviceRecheckStatusKeptAckRejected.
  ///
  /// In zh, this message translates to:
  /// **'设备拒绝了删除请求 · 设备副本已保留'**
  String get settingsDeviceRecheckStatusKeptAckRejected;

  /// No description provided for @settingsDeviceRecheckStatusKeptStillPresent.
  ///
  /// In zh, this message translates to:
  /// **'设备上仍有该设备副本 · 可重试删除'**
  String get settingsDeviceRecheckStatusKeptStillPresent;

  /// No description provided for @settingsDeviceRecheckStatusKeptSuperseded.
  ///
  /// In zh, this message translates to:
  /// **'已开始新录音 · 上一条设备副本已保留'**
  String get settingsDeviceRecheckStatusKeptSuperseded;

  /// No description provided for @settingsDeviceRecheckStatusKeptFileIdReused.
  ///
  /// In zh, this message translates to:
  /// **'设备副本编号已变化 · 已保留'**
  String get settingsDeviceRecheckStatusKeptFileIdReused;

  /// No description provided for @settingsDeviceRecheckStatusKeptLocalConfirmed.
  ///
  /// In zh, this message translates to:
  /// **'本地副本已确认 · 设备副本已保留'**
  String get settingsDeviceRecheckStatusKeptLocalConfirmed;

  /// No description provided for @settingsDeviceRecheckStatusKept.
  ///
  /// In zh, this message translates to:
  /// **'设备副本已保留'**
  String get settingsDeviceRecheckStatusKept;

  /// No description provided for @settingsDeviceRecheckKept.
  ///
  /// In zh, this message translates to:
  /// **'保留：{reason}'**
  String settingsDeviceRecheckKept(String reason);

  /// No description provided for @settingsDeviceRecheckUnavailableWithReason.
  ///
  /// In zh, this message translates to:
  /// **'不可用：{reason}。{hint}'**
  String settingsDeviceRecheckUnavailableWithReason(String reason, String hint);

  /// No description provided for @settingsDeviceRecheckUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'不可用：当前无法确认。{hint}'**
  String settingsDeviceRecheckUnavailable(String hint);

  /// No description provided for @settingsDeviceRecheckUnavailableHint.
  ///
  /// In zh, this message translates to:
  /// **'请先连接设备、开启「用完自动清理设备录音」，并等待录音、导出或清理结束后重试'**
  String get settingsDeviceRecheckUnavailableHint;

  /// No description provided for @settingsDeviceRecheckResultDeleted.
  ///
  /// In zh, this message translates to:
  /// **'已删除设备副本'**
  String get settingsDeviceRecheckResultDeleted;

  /// No description provided for @settingsDeviceRecheckConfirmTitle.
  ///
  /// In zh, this message translates to:
  /// **'确认删除设备副本？'**
  String get settingsDeviceRecheckConfirmTitle;

  /// No description provided for @settingsDeviceRecheckConfirmBody.
  ///
  /// In zh, this message translates to:
  /// **'只会在同一套完整性与设备清单校验通过时请求删除设备副本；Mac 本地副本会保留。此操作无法撤销。'**
  String get settingsDeviceRecheckConfirmBody;

  /// No description provided for @settingsDeviceRecheckConfirmDelete.
  ///
  /// In zh, this message translates to:
  /// **'确认删除'**
  String get settingsDeviceRecheckConfirmDelete;

  /// No description provided for @settingsDeviceRecheckEmpty.
  ///
  /// In zh, this message translates to:
  /// **'没有可重新校验的设备副本。'**
  String get settingsDeviceRecheckEmpty;

  /// No description provided for @settingsDeviceRecheckRun.
  ///
  /// In zh, this message translates to:
  /// **'重新校验'**
  String get settingsDeviceRecheckRun;

  /// No description provided for @bridgeStatusLabel.
  ///
  /// In zh, this message translates to:
  /// **'桥接状态'**
  String get bridgeStatusLabel;

  /// No description provided for @asrSettingsTimeoutRangeError.
  ///
  /// In zh, this message translates to:
  /// **'请求超时需为 {minMs}–{maxMs} 毫秒（即 1–120 秒，默认 {defaultMs}）'**
  String asrSettingsTimeoutRangeError(int minMs, int maxMs, int defaultMs);

  /// No description provided for @asrSettingsChunkRangeError.
  ///
  /// In zh, this message translates to:
  /// **'批量分块需为 {minSeconds}–{maxSeconds} 的整数秒（默认 {defaultSeconds}）'**
  String asrSettingsChunkRangeError(
    int minSeconds,
    int maxSeconds,
    int defaultSeconds,
  );

  /// No description provided for @asrSettingsUnsavedSnack.
  ///
  /// In zh, this message translates to:
  /// **'未保存：{error}'**
  String asrSettingsUnsavedSnack(String error);

  /// No description provided for @asrSettingsNotTestedSnack.
  ///
  /// In zh, this message translates to:
  /// **'未实测：{error}'**
  String asrSettingsNotTestedSnack(String error);

  /// No description provided for @asrSettingsSwitchTitle.
  ///
  /// In zh, this message translates to:
  /// **'录音时自动转写'**
  String get asrSettingsSwitchTitle;

  /// No description provided for @asrSettingsLoadingConfig.
  ///
  /// In zh, this message translates to:
  /// **'正在读取服务配置…'**
  String get asrSettingsLoadingConfig;

  /// No description provided for @asrSettingsBaseUrlLabel.
  ///
  /// In zh, this message translates to:
  /// **'服务地址'**
  String get asrSettingsBaseUrlLabel;

  /// No description provided for @asrSettingsHideKeyTooltip.
  ///
  /// In zh, this message translates to:
  /// **'隐藏 API Key'**
  String get asrSettingsHideKeyTooltip;

  /// No description provided for @asrSettingsShowKeyTooltip.
  ///
  /// In zh, this message translates to:
  /// **'显示 API Key'**
  String get asrSettingsShowKeyTooltip;

  /// No description provided for @asrSettingsClearSavedKey.
  ///
  /// In zh, this message translates to:
  /// **'清除已保存的 API Key'**
  String get asrSettingsClearSavedKey;

  /// No description provided for @asrSettingsClearKeyPending.
  ///
  /// In zh, this message translates to:
  /// **'保存后将清除 API Key'**
  String get asrSettingsClearKeyPending;

  /// No description provided for @asrSettingsModelLabel.
  ///
  /// In zh, this message translates to:
  /// **'模型'**
  String get asrSettingsModelLabel;

  /// No description provided for @asrSettingsModelHint.
  ///
  /// In zh, this message translates to:
  /// **'留空使用服务端默认'**
  String get asrSettingsModelHint;

  /// No description provided for @asrSettingsLanguageLabel.
  ///
  /// In zh, this message translates to:
  /// **'语言'**
  String get asrSettingsLanguageLabel;

  /// No description provided for @asrSettingsLanguageHint.
  ///
  /// In zh, this message translates to:
  /// **'zh / en；留空自动'**
  String get asrSettingsLanguageHint;

  /// No description provided for @asrSettingsProtocolHint.
  ///
  /// In zh, this message translates to:
  /// **'原生 /inference 固定使用批量模式；API Key 可留空（匿名发送）。'**
  String get asrSettingsProtocolHint;

  /// No description provided for @asrSettingsChunkLabel.
  ///
  /// In zh, this message translates to:
  /// **'批量分块（秒）'**
  String get asrSettingsChunkLabel;

  /// No description provided for @asrSettingsDefaultHint.
  ///
  /// In zh, this message translates to:
  /// **'默认 {value}'**
  String asrSettingsDefaultHint(int value);

  /// No description provided for @asrSettingsTimeoutLabel.
  ///
  /// In zh, this message translates to:
  /// **'请求超时（毫秒）'**
  String get asrSettingsTimeoutLabel;

  /// No description provided for @asrSettingsTesting.
  ///
  /// In zh, this message translates to:
  /// **'正在实测…'**
  String get asrSettingsTesting;

  /// No description provided for @asrSettingsTestAction.
  ///
  /// In zh, this message translates to:
  /// **'发送测试音频'**
  String get asrSettingsTestAction;

  /// No description provided for @asrSettingsSaveAction.
  ///
  /// In zh, this message translates to:
  /// **'保存'**
  String get asrSettingsSaveAction;

  /// No description provided for @asrSettingsSubtitleUnconfigured.
  ///
  /// In zh, this message translates to:
  /// **'未配置 ASR 服务；填写地址后即可开启。'**
  String get asrSettingsSubtitleUnconfigured;

  /// No description provided for @asrSettingsSubtitleUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'ASR 服务不可用，功能已停用；录音不受影响。'**
  String get asrSettingsSubtitleUnavailable;

  /// No description provided for @asrSettingsSubtitleStarting.
  ///
  /// In zh, this message translates to:
  /// **'正在连接 ASR 服务…录音中实时显示初稿。'**
  String get asrSettingsSubtitleStarting;

  /// No description provided for @asrSettingsSubtitleReady.
  ///
  /// In zh, this message translates to:
  /// **'ASR 服务已就绪。录音中实时显示初稿，结束后整段精修。'**
  String get asrSettingsSubtitleReady;

  /// No description provided for @asrSettingsSubtitleFailed.
  ///
  /// In zh, this message translates to:
  /// **'ASR 服务会话中断；录音不受影响。'**
  String get asrSettingsSubtitleFailed;

  /// No description provided for @asrSettingsSubtitleStopped.
  ///
  /// In zh, this message translates to:
  /// **'开启后录音中实时显示文字初稿，结束后整段精修。默认关闭。'**
  String get asrSettingsSubtitleStopped;

  /// No description provided for @asrSettingsTestResultHint.
  ///
  /// In zh, this message translates to:
  /// **'只证明服务接受上传并返回了响应；流式模式仍需真实录音验证。'**
  String get asrSettingsTestResultHint;

  /// No description provided for @presetLabelLocal.
  ///
  /// In zh, this message translates to:
  /// **'本地服务'**
  String get presetLabelLocal;

  /// No description provided for @asrConfigModeAuto.
  ///
  /// In zh, this message translates to:
  /// **'自动'**
  String get asrConfigModeAuto;

  /// No description provided for @asrConfigModeStream.
  ///
  /// In zh, this message translates to:
  /// **'流式'**
  String get asrConfigModeStream;

  /// No description provided for @asrConfigModeBatch.
  ///
  /// In zh, this message translates to:
  /// **'批量'**
  String get asrConfigModeBatch;

  /// No description provided for @asrConfigProtocolOpenAi.
  ///
  /// In zh, this message translates to:
  /// **'OpenAI 兼容'**
  String get asrConfigProtocolOpenAi;

  /// No description provided for @asrConfigProtocolInference.
  ///
  /// In zh, this message translates to:
  /// **'原生 /inference'**
  String get asrConfigProtocolInference;

  /// No description provided for @statusAutoRetry.
  ///
  /// In zh, this message translates to:
  /// **'{reason}，{seconds} 秒后自动重试…'**
  String statusAutoRetry(String reason, int seconds);

  /// No description provided for @statusReasonDeviceNotFound.
  ///
  /// In zh, this message translates to:
  /// **'未找到已绑定设备'**
  String get statusReasonDeviceNotFound;

  /// No description provided for @statusReasonScanStartFailed.
  ///
  /// In zh, this message translates to:
  /// **'扫描启动失败'**
  String get statusReasonScanStartFailed;

  /// No description provided for @statusAutoStartCancelled.
  ///
  /// In zh, this message translates to:
  /// **'自动开始已取消'**
  String get statusAutoStartCancelled;

  /// No description provided for @statusShortcutNotStarted.
  ///
  /// In zh, this message translates to:
  /// **'快捷录音未开始'**
  String get statusShortcutNotStarted;

  /// No description provided for @statusShortcutStarting.
  ///
  /// In zh, this message translates to:
  /// **'正在开始快捷录音…'**
  String get statusShortcutStarting;

  /// No description provided for @statusShortcutPreparingConnection.
  ///
  /// In zh, this message translates to:
  /// **'快捷录音：正在准备连接…'**
  String get statusShortcutPreparingConnection;

  /// No description provided for @statusShortcutConnecting.
  ///
  /// In zh, this message translates to:
  /// **'快捷录音：正在连接 {name}…'**
  String statusShortcutConnecting(String name);

  /// No description provided for @statusNoActiveRecording.
  ///
  /// In zh, this message translates to:
  /// **'当前没有录音'**
  String get statusNoActiveRecording;

  /// No description provided for @statusNoPausedRecording.
  ///
  /// In zh, this message translates to:
  /// **'当前没有暂停的录音'**
  String get statusNoPausedRecording;

  /// No description provided for @statusCheckingBluetooth.
  ///
  /// In zh, this message translates to:
  /// **'正在检查蓝牙…'**
  String get statusCheckingBluetooth;

  /// No description provided for @statusRestoringConnection.
  ///
  /// In zh, this message translates to:
  /// **'正在恢复 {name} 的连接…'**
  String statusRestoringConnection(String name);

  /// No description provided for @statusScanningSoundcore.
  ///
  /// In zh, this message translates to:
  /// **'正在扫描 soundcore Work（D3200）…'**
  String get statusScanningSoundcore;

  /// No description provided for @statusConnectingTo.
  ///
  /// In zh, this message translates to:
  /// **'正在连接 {name}…'**
  String statusConnectingTo(String name);

  /// No description provided for @statusBatchDownloaded.
  ///
  /// In zh, this message translates to:
  /// **'已下载 {count} 个录音'**
  String statusBatchDownloaded(int count);

  /// No description provided for @statusBatchDownloadedPartial.
  ///
  /// In zh, this message translates to:
  /// **'已下载 {downloaded} 个录音，{pending} 个未完成'**
  String statusBatchDownloadedPartial(int downloaded, int pending);

  /// No description provided for @statusBatchDownloadStopped.
  ///
  /// In zh, this message translates to:
  /// **'已停止批量下载'**
  String get statusBatchDownloadStopped;

  /// No description provided for @statusSelectedHaveLocalCopy.
  ///
  /// In zh, this message translates to:
  /// **'所选录音均已有本地副本'**
  String get statusSelectedHaveLocalCopy;

  /// No description provided for @statusSavedCopies.
  ///
  /// In zh, this message translates to:
  /// **'已另存 {audios} 个录音、{transcripts} 份转写'**
  String statusSavedCopies(int audios, int transcripts);

  /// No description provided for @statusSavedCopiesWithFailures.
  ///
  /// In zh, this message translates to:
  /// **'另存完成：{audios} 个录音，{failed} 个失败'**
  String statusSavedCopiesWithFailures(int audios, int failed);

  /// No description provided for @statusDeletedLocal.
  ///
  /// In zh, this message translates to:
  /// **'已删除 {count} 个本地录音'**
  String statusDeletedLocal(int count);

  /// No description provided for @statusRenamedTo.
  ///
  /// In zh, this message translates to:
  /// **'已重命名为 {name}'**
  String statusRenamedTo(String name);

  /// No description provided for @statusRenameSummaryRenamedUnchanged.
  ///
  /// In zh, this message translates to:
  /// **'已重命名 {renamed} 个录音，{unchanged} 个未修改'**
  String statusRenameSummaryRenamedUnchanged(int renamed, int unchanged);

  /// No description provided for @statusRenameSummaryAll.
  ///
  /// In zh, this message translates to:
  /// **'已重命名 {renamed} 个录音，{unchanged} 个未修改，{failed} 个失败'**
  String statusRenameSummaryAll(int renamed, int unchanged, int failed);

  /// No description provided for @statusRenameSummaryUnchanged.
  ///
  /// In zh, this message translates to:
  /// **'{count} 个未修改'**
  String statusRenameSummaryUnchanged(int count);

  /// No description provided for @statusRenameSummaryUnchangedFailed.
  ///
  /// In zh, this message translates to:
  /// **'{unchanged} 个未修改，{failed} 个失败'**
  String statusRenameSummaryUnchangedFailed(int unchanged, int failed);

  /// No description provided for @statusRenameSummaryFailed.
  ///
  /// In zh, this message translates to:
  /// **'{count} 个失败'**
  String statusRenameSummaryFailed(int count);

  /// No description provided for @statusDeleteUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'暂时无法删除'**
  String get statusDeleteUnavailable;

  /// No description provided for @statusDeletingFiles.
  ///
  /// In zh, this message translates to:
  /// **'正在删除文件…'**
  String get statusDeletingFiles;

  /// No description provided for @statusDeletingProgress.
  ///
  /// In zh, this message translates to:
  /// **'正在删除 {index}/{total}…'**
  String statusDeletingProgress(int index, int total);

  /// No description provided for @statusDeleteResultUnconfirmed.
  ///
  /// In zh, this message translates to:
  /// **'删除结果未确认'**
  String get statusDeleteResultUnconfirmed;

  /// No description provided for @statusPreparingDownload.
  ///
  /// In zh, this message translates to:
  /// **'正在准备下载…'**
  String get statusPreparingDownload;

  /// No description provided for @statusOpeningDeviceWifi.
  ///
  /// In zh, this message translates to:
  /// **'正在开启设备 Wi‑Fi…'**
  String get statusOpeningDeviceWifi;

  /// No description provided for @statusConnectDeviceWifi.
  ///
  /// In zh, this message translates to:
  /// **'请连接 Wi‑Fi「{ssid}」，然后点「继续导出」'**
  String statusConnectDeviceWifi(String ssid);

  /// No description provided for @statusWifiTransferDecrypting.
  ///
  /// In zh, this message translates to:
  /// **'正在通过 Wi‑Fi 传输并解密…'**
  String get statusWifiTransferDecrypting;

  /// No description provided for @statusWifiTransferring.
  ///
  /// In zh, this message translates to:
  /// **'正在通过 Wi‑Fi 传输…'**
  String get statusWifiTransferring;

  /// No description provided for @statusExportFailed.
  ///
  /// In zh, this message translates to:
  /// **'导出失败'**
  String get statusExportFailed;

  /// No description provided for @statusCannotPlay.
  ///
  /// In zh, this message translates to:
  /// **'无法播放'**
  String get statusCannotPlay;

  /// No description provided for @statusPreparingPlaybackNamed.
  ///
  /// In zh, this message translates to:
  /// **'正在准备播放 {name}…'**
  String statusPreparingPlaybackNamed(String name);

  /// No description provided for @statusPlayingNamed.
  ///
  /// In zh, this message translates to:
  /// **'正在播放 {name}'**
  String statusPlayingNamed(String name);

  /// No description provided for @statusCredentialsCopied.
  ///
  /// In zh, this message translates to:
  /// **'凭证已复制'**
  String get statusCredentialsCopied;

  /// No description provided for @statusWifiCredentialsClipboard.
  ///
  /// In zh, this message translates to:
  /// **'SSID：{ssid}\n密码：{password}'**
  String statusWifiCredentialsClipboard(String ssid, String password);

  /// No description provided for @statusCurrentRecordingTitle.
  ///
  /// In zh, this message translates to:
  /// **'当前录音'**
  String get statusCurrentRecordingTitle;

  /// No description provided for @statusRecordingStopped.
  ///
  /// In zh, this message translates to:
  /// **'已停止录音'**
  String get statusRecordingStopped;

  /// No description provided for @statusStateWithDuration.
  ///
  /// In zh, this message translates to:
  /// **'{label}（{durationSec}s）'**
  String statusStateWithDuration(String label, int durationSec);

  /// No description provided for @statusRecordingSaving.
  ///
  /// In zh, this message translates to:
  /// **'录音正在保存'**
  String get statusRecordingSaving;

  /// No description provided for @statusExportingRecording.
  ///
  /// In zh, this message translates to:
  /// **'正在导出录音'**
  String get statusExportingRecording;

  /// No description provided for @statusDeviceAlreadyRecording.
  ///
  /// In zh, this message translates to:
  /// **'设备已在录音'**
  String get statusDeviceAlreadyRecording;

  /// No description provided for @statusDeviceRecordingUnknown.
  ///
  /// In zh, this message translates to:
  /// **'无法确认设备录音状态'**
  String get statusDeviceRecordingUnknown;

  /// No description provided for @statusDeviceIdleUnconfirmed.
  ///
  /// In zh, this message translates to:
  /// **'无法确认设备空闲，请重试'**
  String get statusDeviceIdleUnconfirmed;

  /// No description provided for @statusSavingPreviousTake.
  ///
  /// In zh, this message translates to:
  /// **'正在保存上一段，将自动开始…'**
  String get statusSavingPreviousTake;

  /// No description provided for @statusLiveRecordingSaved.
  ///
  /// In zh, this message translates to:
  /// **'实时录音已保存 {name}（{size} KB）'**
  String statusLiveRecordingSaved(String name, String size);

  /// No description provided for @statusDecryptFailedReconnect.
  ///
  /// In zh, this message translates to:
  /// **'录音暂时无法解密，请重新连接设备后重试'**
  String get statusDecryptFailedReconnect;

  /// No description provided for @statusLiveWaitingForFile.
  ///
  /// In zh, this message translates to:
  /// **'实时传输：等待当前录音文件…'**
  String get statusLiveWaitingForFile;

  /// No description provided for @statusCheckingUnexported.
  ///
  /// In zh, this message translates to:
  /// **'正在检查未导出录音…'**
  String get statusCheckingUnexported;

  /// No description provided for @statusWaitingForRecordingStart.
  ///
  /// In zh, this message translates to:
  /// **'等待录音开始…'**
  String get statusWaitingForRecordingStart;

  /// No description provided for @statusReceivingRecording.
  ///
  /// In zh, this message translates to:
  /// **'正在接收录音…'**
  String get statusReceivingRecording;

  /// No description provided for @statusAutoConnectingBound.
  ///
  /// In zh, this message translates to:
  /// **'正在自动连接已绑定设备…'**
  String get statusAutoConnectingBound;

  /// No description provided for @statusDeviceResetDone.
  ///
  /// In zh, this message translates to:
  /// **'设备已重置'**
  String get statusDeviceResetDone;

  /// No description provided for @errorDeviceResetFailed.
  ///
  /// In zh, this message translates to:
  /// **'重置失败'**
  String get errorDeviceResetFailed;

  /// No description provided for @statusClockSynced.
  ///
  /// In zh, this message translates to:
  /// **'时钟已同步'**
  String get statusClockSynced;

  /// No description provided for @errorClockSyncFailed.
  ///
  /// In zh, this message translates to:
  /// **'时钟同步失败'**
  String get errorClockSyncFailed;

  /// No description provided for @statusDeviceReady.
  ///
  /// In zh, this message translates to:
  /// **'设备已就绪'**
  String get statusDeviceReady;

  /// No description provided for @statusDevicePrepareFailed.
  ///
  /// In zh, this message translates to:
  /// **'设备准备失败，请重新连接'**
  String get statusDevicePrepareFailed;

  /// No description provided for @statusTranscriptionUnpersisted.
  ///
  /// In zh, this message translates to:
  /// **'已转写但无法写入本地转写库，重启后可能丢失'**
  String get statusTranscriptionUnpersisted;

  /// No description provided for @statusSkipped.
  ///
  /// In zh, this message translates to:
  /// **'已跳过'**
  String get statusSkipped;

  /// No description provided for @statusWavCleanupPartialKept.
  ///
  /// In zh, this message translates to:
  /// **'已清理 {deleted} 个 WAV，{kept} 个已保留'**
  String statusWavCleanupPartialKept(int deleted, int kept);

  /// No description provided for @errorAllExported.
  ///
  /// In zh, this message translates to:
  /// **'所有录音均已导出'**
  String get errorAllExported;

  /// No description provided for @errorSelectedExported.
  ///
  /// In zh, this message translates to:
  /// **'所选录音均已导出'**
  String get errorSelectedExported;

  /// No description provided for @errorAppExiting.
  ///
  /// In zh, this message translates to:
  /// **'应用正在退出'**
  String get errorAppExiting;

  /// No description provided for @errorAutoTransferBusy.
  ///
  /// In zh, this message translates to:
  /// **'正在自动传输，请稍后再试'**
  String get errorAutoTransferBusy;

  /// No description provided for @errorBatchDownloadBusy.
  ///
  /// In zh, this message translates to:
  /// **'正在批量下载，请稍后再试'**
  String get errorBatchDownloadBusy;

  /// No description provided for @errorConnectionInterrupted.
  ///
  /// In zh, this message translates to:
  /// **'连接中断'**
  String get errorConnectionInterrupted;

  /// No description provided for @errorDownloadCancelled.
  ///
  /// In zh, this message translates to:
  /// **'下载已取消'**
  String get errorDownloadCancelled;

  /// No description provided for @statusDownloadFailed.
  ///
  /// In zh, this message translates to:
  /// **'下载失败'**
  String get statusDownloadFailed;

  /// No description provided for @errorRecordingInUse.
  ///
  /// In zh, this message translates to:
  /// **'录音正在使用'**
  String get errorRecordingInUse;

  /// No description provided for @errorBatchDownloadStoppedDisconnected.
  ///
  /// In zh, this message translates to:
  /// **'连接中断，批量下载已停止'**
  String get errorBatchDownloadStoppedDisconnected;

  /// No description provided for @errorBatchDownloadStoppedRecordingInUse.
  ///
  /// In zh, this message translates to:
  /// **'录音正在使用，批量下载已停止'**
  String get errorBatchDownloadStoppedRecordingInUse;

  /// No description provided for @errorBatchDownloadIncomplete.
  ///
  /// In zh, this message translates to:
  /// **'有 {count} 个录音未下载完成'**
  String errorBatchDownloadIncomplete(int count);

  /// No description provided for @errorBatchDownloadInProgressExport.
  ///
  /// In zh, this message translates to:
  /// **'批量下载进行中，请稍后再导出'**
  String get errorBatchDownloadInProgressExport;

  /// No description provided for @errorConnectBleFirst.
  ///
  /// In zh, this message translates to:
  /// **'请先通过 BLE 连接'**
  String get errorConnectBleFirst;

  /// No description provided for @errorConnectionSwitched.
  ///
  /// In zh, this message translates to:
  /// **'连接已切换'**
  String get errorConnectionSwitched;

  /// No description provided for @errorConnectionNotKept.
  ///
  /// In zh, this message translates to:
  /// **'连接未能保持'**
  String get errorConnectionNotKept;

  /// No description provided for @errorDeleteAfterSave.
  ///
  /// In zh, this message translates to:
  /// **'录音保存后再删除'**
  String get errorDeleteAfterSave;

  /// No description provided for @errorDeleteFailedRetry.
  ///
  /// In zh, this message translates to:
  /// **'无法删除，请稍后重试'**
  String get errorDeleteFailedRetry;

  /// No description provided for @errorDeleteUnconfirmedRefresh.
  ///
  /// In zh, this message translates to:
  /// **'{count} 个录音未确认删除，请刷新后重试'**
  String errorDeleteUnconfirmedRefresh(int count);

  /// No description provided for @errorDestinationNotWritable.
  ///
  /// In zh, this message translates to:
  /// **'无法写入所选文件夹，请更换位置后重试'**
  String get errorDestinationNotWritable;

  /// No description provided for @errorDeviceAlreadyRecording.
  ///
  /// In zh, this message translates to:
  /// **'设备已在录音，请先在设备上结束当前录音'**
  String get errorDeviceAlreadyRecording;

  /// No description provided for @errorDeviceBusyLater.
  ///
  /// In zh, this message translates to:
  /// **'设备正忙，请稍后再试'**
  String get errorDeviceBusyLater;

  /// No description provided for @errorDeviceBusyPressAgain.
  ///
  /// In zh, this message translates to:
  /// **'设备正忙，请稍后再按一次操作按钮'**
  String get errorDeviceBusyPressAgain;

  /// No description provided for @errorDeviceDeleteConfirming.
  ///
  /// In zh, this message translates to:
  /// **'设备端删除确认中，请稍后重试'**
  String get errorDeviceDeleteConfirming;

  /// No description provided for @errorDeviceMayBeRecording.
  ///
  /// In zh, this message translates to:
  /// **'设备可能已在录音，请稍后重试'**
  String get errorDeviceMayBeRecording;

  /// No description provided for @errorDeviceMayStillRecord.
  ///
  /// In zh, this message translates to:
  /// **'设备可能仍在录音，请重新连接或先在设备上结束录音'**
  String get errorDeviceMayStillRecord;

  /// No description provided for @errorDeviceNotReadyLive.
  ///
  /// In zh, this message translates to:
  /// **'设备未就绪，无法接收实时录音'**
  String get errorDeviceNotReadyLive;

  /// No description provided for @statusDevicePrepareTimeout.
  ///
  /// In zh, this message translates to:
  /// **'设备准备超时，请重新连接'**
  String get statusDevicePrepareTimeout;

  /// No description provided for @errorDeviceNotInScan.
  ///
  /// In zh, this message translates to:
  /// **'设备已不在扫描结果中，请重新扫描'**
  String get errorDeviceNotInScan;

  /// No description provided for @errorNoSavedDevice.
  ///
  /// In zh, this message translates to:
  /// **'没有已保存的设备，请先扫描附近设备'**
  String get errorNoSavedDevice;

  /// No description provided for @errorDeviceStillRecordingDisconnect.
  ///
  /// In zh, this message translates to:
  /// **'设备可能仍在录音，请先结束录音再断开连接'**
  String get errorDeviceStillRecordingDisconnect;

  /// No description provided for @errorEncryptedFileCannotExport.
  ///
  /// In zh, this message translates to:
  /// **'加密文件无法导出'**
  String get errorEncryptedFileCannotExport;

  /// No description provided for @errorExportingCannotConnect.
  ///
  /// In zh, this message translates to:
  /// **'正在导出录音，暂时无法连接设备'**
  String get errorExportingCannotConnect;

  /// No description provided for @errorExportingCannotStart.
  ///
  /// In zh, this message translates to:
  /// **'正在导出录音，暂时无法开始新的录音'**
  String get errorExportingCannotStart;

  /// No description provided for @errorFileEmptyCannotPlay.
  ///
  /// In zh, this message translates to:
  /// **'文件为空，无法播放'**
  String get errorFileEmptyCannotPlay;

  /// No description provided for @errorFileNotFound.
  ///
  /// In zh, this message translates to:
  /// **'文件不存在'**
  String get errorFileNotFound;

  /// No description provided for @errorFileFailureLine.
  ///
  /// In zh, this message translates to:
  /// **'{name}：{reason}'**
  String errorFileFailureLine(String name, String reason);

  /// No description provided for @errorRecordingFileMissing.
  ///
  /// In zh, this message translates to:
  /// **'录音文件不存在'**
  String get errorRecordingFileMissing;

  /// No description provided for @errorFileGoneRefresh.
  ///
  /// In zh, this message translates to:
  /// **'文件已不存在，请刷新列表'**
  String get errorFileGoneRefresh;

  /// No description provided for @errorInvalidPlayableAudio.
  ///
  /// In zh, this message translates to:
  /// **'封装后的音频无效（{bytes}B）'**
  String errorInvalidPlayableAudio(int bytes);

  /// No description provided for @errorLocalDirInaccessible.
  ///
  /// In zh, this message translates to:
  /// **'本地录音目录暂时不可访问，未删除任何录音；请检查权限后重试'**
  String get errorLocalDirInaccessible;

  /// No description provided for @errorNoFilesSelected.
  ///
  /// In zh, this message translates to:
  /// **'未选择文件'**
  String get errorNoFilesSelected;

  /// No description provided for @errorNotConnectedDeleteAfterSave.
  ///
  /// In zh, this message translates to:
  /// **'未连接；录音保存后再删除'**
  String get errorNotConnectedDeleteAfterSave;

  /// No description provided for @errorPausedResumeOrStop.
  ///
  /// In zh, this message translates to:
  /// **'录音已暂停，请继续或结束当前录音'**
  String get errorPausedResumeOrStop;

  /// No description provided for @errorPlaybackControlFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法控制播放，请重新打开录音'**
  String get errorPlaybackControlFailed;

  /// No description provided for @errorPlaybackFailedRedownload.
  ///
  /// In zh, this message translates to:
  /// **'无法播放录音，请重新下载后重试'**
  String get errorPlaybackFailedRedownload;

  /// No description provided for @errorPlaybackSpeedFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法更改播放速度，请重试'**
  String get errorPlaybackSpeedFailed;

  /// No description provided for @errorPlayableFileFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法生成可播放文件'**
  String get errorPlayableFileFailed;

  /// No description provided for @errorPreviousRecordingSaving.
  ///
  /// In zh, this message translates to:
  /// **'上一段录音正在保存，请稍后再开始'**
  String get errorPreviousRecordingSaving;

  /// No description provided for @errorRecordingNotFoundRedownload.
  ///
  /// In zh, this message translates to:
  /// **'找不到录音，请重新下载'**
  String get errorRecordingNotFoundRedownload;

  /// No description provided for @errorRecordingNotFoundRefresh.
  ///
  /// In zh, this message translates to:
  /// **'录音不存在，请刷新后重试'**
  String get errorRecordingNotFoundRefresh;

  /// No description provided for @errorShortcutScanTimeout.
  ///
  /// In zh, this message translates to:
  /// **'未在 30 秒内找到已绑定的录音豆，请靠近设备后重试'**
  String get errorShortcutScanTimeout;

  /// No description provided for @errorShortcutTargetChanged.
  ///
  /// In zh, this message translates to:
  /// **'快捷录音目标已变更，请重新连接后重试'**
  String get errorShortcutTargetChanged;

  /// No description provided for @errorShortcutConnectionEnding.
  ///
  /// In zh, this message translates to:
  /// **'连接正在结束，请稍后重试'**
  String get errorShortcutConnectionEnding;

  /// No description provided for @errorShortcutNoBoundDevice.
  ///
  /// In zh, this message translates to:
  /// **'未找到已绑定的录音豆，请先在应用中连接设备'**
  String get errorShortcutNoBoundDevice;

  /// No description provided for @errorSpeakerNameTooLong.
  ///
  /// In zh, this message translates to:
  /// **'说话人姓名不能超过 40 个字符'**
  String get errorSpeakerNameTooLong;

  /// No description provided for @errorSpeakerNotFound.
  ///
  /// In zh, this message translates to:
  /// **'说话人不存在'**
  String get errorSpeakerNotFound;

  /// No description provided for @errorSaveBeforeReset.
  ///
  /// In zh, this message translates to:
  /// **'录音保存后再重置'**
  String get errorSaveBeforeReset;

  /// No description provided for @errorSaveBeforeExport.
  ///
  /// In zh, this message translates to:
  /// **'录音保存后再导出'**
  String get errorSaveBeforeExport;

  /// No description provided for @errorSavingTryAgainButton.
  ///
  /// In zh, this message translates to:
  /// **'录音正在保存，请稍后再按一次操作按钮'**
  String get errorSavingTryAgainButton;

  /// No description provided for @errorTranscriptionBusy.
  ///
  /// In zh, this message translates to:
  /// **'已有转写任务在进行'**
  String get errorTranscriptionBusy;

  /// No description provided for @errorTranscriptionEmpty.
  ///
  /// In zh, this message translates to:
  /// **'未识别到文字'**
  String get errorTranscriptionEmpty;

  /// No description provided for @errorTranscriptionFailed.
  ///
  /// In zh, this message translates to:
  /// **'转写失败：{detail}'**
  String errorTranscriptionFailed(String detail);

  /// No description provided for @errorTranscriptionInProgress.
  ///
  /// In zh, this message translates to:
  /// **'正在转写录音，请稍后重试'**
  String get errorTranscriptionInProgress;

  /// No description provided for @errorTranscriptStoreUnreadable.
  ///
  /// In zh, this message translates to:
  /// **'无法读取本地转写，请重启应用后重试'**
  String get errorTranscriptStoreUnreadable;

  /// No description provided for @errorUnknownRecordingId.
  ///
  /// In zh, this message translates to:
  /// **'无法识别录音编号'**
  String get errorUnknownRecordingId;

  /// No description provided for @errorWavCleanupStale.
  ///
  /// In zh, this message translates to:
  /// **'所选 WAV 已变化，请刷新后重试'**
  String get errorWavCleanupStale;

  /// No description provided for @errorWavCleanupTranscriptSaveFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法保存转写，WAV 已保留'**
  String get errorWavCleanupTranscriptSaveFailed;

  /// No description provided for @errorWavCleanupTranscriptUnreadable.
  ///
  /// In zh, this message translates to:
  /// **'无法读取本地转写，WAV 已保留'**
  String get errorWavCleanupTranscriptUnreadable;

  /// No description provided for @errorWavCleanupNothingSelected.
  ///
  /// In zh, this message translates to:
  /// **'没有选择要清理的 WAV'**
  String get errorWavCleanupNothingSelected;

  /// No description provided for @errorTransferBusyRetry.
  ///
  /// In zh, this message translates to:
  /// **'当前有导出/下载任务，请稍后重试'**
  String get errorTransferBusyRetry;

  /// No description provided for @errorCannotStartRecording.
  ///
  /// In zh, this message translates to:
  /// **'无法开始录音'**
  String get errorCannotStartRecording;

  /// No description provided for @errorSaveThenRetry.
  ///
  /// In zh, this message translates to:
  /// **'录音保存后再试'**
  String get errorSaveThenRetry;

  /// No description provided for @errorWriteTranscriptFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法写入转写'**
  String get errorWriteTranscriptFailed;

  /// No description provided for @errorCleanupStateWriteFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法记录清理状态'**
  String get errorCleanupStateWriteFailed;

  /// No description provided for @errorDisconnectedReconnect.
  ///
  /// In zh, this message translates to:
  /// **'连接已断开，请重新连接后重试'**
  String get errorDisconnectedReconnect;

  /// No description provided for @errorDeviceWifiNotReady.
  ///
  /// In zh, this message translates to:
  /// **'设备 Wi‑Fi 未就绪，请重新开始导出'**
  String get errorDeviceWifiNotReady;

  /// No description provided for @errorSeekFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法跳转，请重试'**
  String get errorSeekFailed;

  /// No description provided for @errorDisconnectBlockedRecording.
  ///
  /// In zh, this message translates to:
  /// **'录音中不能断开连接，请先结束录音'**
  String get errorDisconnectBlockedRecording;

  /// No description provided for @errorConnectBlockedRecording.
  ///
  /// In zh, this message translates to:
  /// **'录音中不能连接设备，请先结束录音'**
  String get errorConnectBlockedRecording;

  /// No description provided for @errorPreviousSaveTimeout.
  ///
  /// In zh, this message translates to:
  /// **'上一段录音保存超时，请稍后再开始'**
  String get errorPreviousSaveTimeout;

  /// No description provided for @snapshotBusyDownloading.
  ///
  /// In zh, this message translates to:
  /// **'正在下载…'**
  String get snapshotBusyDownloading;

  /// No description provided for @snapshotBusyDeleting.
  ///
  /// In zh, this message translates to:
  /// **'正在删除…'**
  String get snapshotBusyDeleting;

  /// No description provided for @snapshotBusySyncing.
  ///
  /// In zh, this message translates to:
  /// **'正在同步…'**
  String get snapshotBusySyncing;

  /// No description provided for @snapshotBusySaving.
  ///
  /// In zh, this message translates to:
  /// **'正在保存…'**
  String get snapshotBusySaving;

  /// No description provided for @snapshotBusyWorking.
  ///
  /// In zh, this message translates to:
  /// **'正在处理…'**
  String get snapshotBusyWorking;

  /// No description provided for @snapshotStateSavingPrevious.
  ///
  /// In zh, this message translates to:
  /// **'正在保存上一段…'**
  String get snapshotStateSavingPrevious;

  /// No description provided for @snapshotStatusReceivingAudio.
  ///
  /// In zh, this message translates to:
  /// **'正在收录音频'**
  String get snapshotStatusReceivingAudio;

  /// No description provided for @snapshotStatusRecordedElapsed.
  ///
  /// In zh, this message translates to:
  /// **'已录 {elapsed}'**
  String snapshotStatusRecordedElapsed(String elapsed);

  /// No description provided for @snapshotStatusPausedKept.
  ///
  /// In zh, this message translates to:
  /// **'已暂停，设备仍保留本次录音'**
  String get snapshotStatusPausedKept;

  /// No description provided for @snapshotStatusDeviceButtonTake.
  ///
  /// In zh, this message translates to:
  /// **'设备按键发起，请在录音豆上按键结束'**
  String get snapshotStatusDeviceButtonTake;

  /// No description provided for @snapshotStatusDeviceButtonTakePaused.
  ///
  /// In zh, this message translates to:
  /// **'设备按键发起，请在录音豆上继续或结束'**
  String get snapshotStatusDeviceButtonTakePaused;

  /// No description provided for @snapshotStatusTakeUnconfirmed.
  ///
  /// In zh, this message translates to:
  /// **'录音状态待确认，请在录音豆上按键结束'**
  String get snapshotStatusTakeUnconfirmed;

  /// No description provided for @detailDeviceTakeTitle.
  ///
  /// In zh, this message translates to:
  /// **'设备按键发起'**
  String get detailDeviceTakeTitle;

  /// No description provided for @detailDeviceTakeHint.
  ///
  /// In zh, this message translates to:
  /// **'请在录音豆上按键结束，设备原文件自动保留'**
  String get detailDeviceTakeHint;

  /// No description provided for @deviceTakeReadOnly.
  ///
  /// In zh, this message translates to:
  /// **'本次录音由设备按键发起，请在录音豆上操作'**
  String get deviceTakeReadOnly;

  /// No description provided for @takeUnconfirmedReadOnly.
  ///
  /// In zh, this message translates to:
  /// **'录音状态待确认，请在录音豆上操作'**
  String get takeUnconfirmedReadOnly;

  /// No description provided for @snapshotBridgeError.
  ///
  /// In zh, this message translates to:
  /// **'桥接异常'**
  String get snapshotBridgeError;

  /// No description provided for @snapshotBridgeErrorReason.
  ///
  /// In zh, this message translates to:
  /// **'桥接异常：{reason}'**
  String snapshotBridgeErrorReason(String reason);

  /// No description provided for @snapshotBridgeErrorWithStep.
  ///
  /// In zh, this message translates to:
  /// **'桥接异常：{reason}；{nextStep}'**
  String snapshotBridgeErrorWithStep(String reason, String nextStep);

  /// No description provided for @snapshotBridgeNotReadyReason.
  ///
  /// In zh, this message translates to:
  /// **'桥接未就绪：{reason}'**
  String snapshotBridgeNotReadyReason(String reason);

  /// No description provided for @snapshotBridgeNotReadyWithStep.
  ///
  /// In zh, this message translates to:
  /// **'桥接未就绪：{reason}；{nextStep}'**
  String snapshotBridgeNotReadyWithStep(String reason, String nextStep);

  /// No description provided for @storageLocalSummary.
  ///
  /// In zh, this message translates to:
  /// **'{count} 个 · {size}'**
  String storageLocalSummary(int count, String size);

  /// No description provided for @storagePendingDeleteLabel.
  ///
  /// In zh, this message translates to:
  /// **'待自动删除 {count}'**
  String storagePendingDeleteLabel(int count);

  /// No description provided for @storageWavSummary.
  ///
  /// In zh, this message translates to:
  /// **'WAV {count} · 可清理约 {size}'**
  String storageWavSummary(int count, String size);

  /// No description provided for @errorListFilesFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法获取录音列表，请重试'**
  String get errorListFilesFailed;

  /// No description provided for @statusRecordingCount.
  ///
  /// In zh, this message translates to:
  /// **'{count} 条录音'**
  String statusRecordingCount(int count);

  /// No description provided for @errorRefreshTimeout.
  ///
  /// In zh, this message translates to:
  /// **'刷新超时，请下拉重试'**
  String get errorRefreshTimeout;

  /// No description provided for @errorLoadAllRecordingsFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法获取全部录音，请刷新重试'**
  String get errorLoadAllRecordingsFailed;

  /// No description provided for @statusListingFilesCount.
  ///
  /// In zh, this message translates to:
  /// **'正在获取录音列表…（{count} 条）'**
  String statusListingFilesCount(int count);

  /// No description provided for @statusRecordingsPageTimeout.
  ///
  /// In zh, this message translates to:
  /// **'{count} 条录音（第 {page} 页无响应）'**
  String statusRecordingsPageTimeout(int count, int page);

  /// No description provided for @statusExportsUpToDate.
  ///
  /// In zh, this message translates to:
  /// **'已导出录音已是最新'**
  String get statusExportsUpToDate;

  /// No description provided for @statusAutoTransfer.
  ///
  /// In zh, this message translates to:
  /// **'自动传输 {completed}/{total} · {title}'**
  String statusAutoTransfer(int completed, int total, String title);

  /// No description provided for @statusAutoTransferProgress.
  ///
  /// In zh, this message translates to:
  /// **'自动传输 {completed}/{total} {percent}% · {received} / {expected} · {title}'**
  String statusAutoTransferProgress(
    int completed,
    int total,
    int percent,
    String received,
    String expected,
    String title,
  );

  /// No description provided for @statusAutoTransferUnknownSize.
  ///
  /// In zh, this message translates to:
  /// **'自动传输 {completed}/{total} · 已收 {received}（大小未知） · {title}'**
  String statusAutoTransferUnknownSize(
    int completed,
    int total,
    String received,
    String title,
  );

  /// No description provided for @errorAutoTransferFailed.
  ///
  /// In zh, this message translates to:
  /// **'有 {count} 条录音自动传输失败，刷新后将重试'**
  String errorAutoTransferFailed(int count);

  /// No description provided for @statusAutoTransferDone.
  ///
  /// In zh, this message translates to:
  /// **'已自动传输 {count} 条录音'**
  String statusAutoTransferDone(int count);

  /// No description provided for @statusAutoTransferIncomplete.
  ///
  /// In zh, this message translates to:
  /// **'自动传输未完成'**
  String get statusAutoTransferIncomplete;

  /// No description provided for @statusMicBoxBattery.
  ///
  /// In zh, this message translates to:
  /// **'麦克风 {mic}% · 充电盒 {box}%'**
  String statusMicBoxBattery(String mic, String box);

  /// No description provided for @statusCharging.
  ///
  /// In zh, this message translates to:
  /// **'充电中…'**
  String get statusCharging;

  /// No description provided for @statusNotCharging.
  ///
  /// In zh, this message translates to:
  /// **'未充电'**
  String get statusNotCharging;

  /// No description provided for @statusFileListRejected.
  ///
  /// In zh, this message translates to:
  /// **'设备拒绝了录音列表请求'**
  String get statusFileListRejected;

  /// No description provided for @errorFileListRejectedFirmware.
  ///
  /// In zh, this message translates to:
  /// **'设备拒绝了录音列表请求，当前固件可能需要官方 App 授权'**
  String get errorFileListRejectedFirmware;

  /// No description provided for @statusFileDeleted.
  ///
  /// In zh, this message translates to:
  /// **'文件已删除'**
  String get statusFileDeleted;

  /// No description provided for @statusDeleteFailed.
  ///
  /// In zh, this message translates to:
  /// **'删除失败'**
  String get statusDeleteFailed;

  /// No description provided for @statusUnbound.
  ///
  /// In zh, this message translates to:
  /// **'已解绑（可重新扫描连接）'**
  String get statusUnbound;

  /// No description provided for @statusUnbindUnconfirmed.
  ///
  /// In zh, this message translates to:
  /// **'解绑结果未确认'**
  String get statusUnbindUnconfirmed;

  /// No description provided for @errorUnbindUnconfirmed.
  ///
  /// In zh, this message translates to:
  /// **'解绑结果未确认，请重新连接后确认设备状态'**
  String get errorUnbindUnconfirmed;

  /// No description provided for @statusUnbindFailed.
  ///
  /// In zh, this message translates to:
  /// **'解绑失败'**
  String get statusUnbindFailed;

  /// No description provided for @errorUnbindFailed.
  ///
  /// In zh, this message translates to:
  /// **'解绑失败，请重新连接后重试'**
  String get errorUnbindFailed;

  /// No description provided for @statusBindUnconfirmed.
  ///
  /// In zh, this message translates to:
  /// **'绑定结果未确认'**
  String get statusBindUnconfirmed;

  /// No description provided for @errorBindUnconfirmed.
  ///
  /// In zh, this message translates to:
  /// **'绑定结果未确认，请重新连接后确认绑定状态'**
  String get errorBindUnconfirmed;

  /// No description provided for @statusBindFailed.
  ///
  /// In zh, this message translates to:
  /// **'绑定失败'**
  String get statusBindFailed;

  /// No description provided for @errorBindFailed.
  ///
  /// In zh, this message translates to:
  /// **'绑定失败，请重新连接后重试'**
  String get errorBindFailed;

  /// No description provided for @statusBindConfirmUnconfirmed.
  ///
  /// In zh, this message translates to:
  /// **'绑定确认结果未确认'**
  String get statusBindConfirmUnconfirmed;

  /// No description provided for @errorBindConfirmUnconfirmed.
  ///
  /// In zh, this message translates to:
  /// **'绑定确认结果未确认，请重新连接后确认绑定状态'**
  String get errorBindConfirmUnconfirmed;

  /// No description provided for @statusBindConfirmFailed.
  ///
  /// In zh, this message translates to:
  /// **'绑定确认失败'**
  String get statusBindConfirmFailed;

  /// No description provided for @statusDownloadingFile.
  ///
  /// In zh, this message translates to:
  /// **'正在下载 {title}…'**
  String statusDownloadingFile(String title);

  /// No description provided for @statusDownloadedFile.
  ///
  /// In zh, this message translates to:
  /// **'已下载 {title}'**
  String statusDownloadedFile(String title);

  /// No description provided for @statusDownloadCancelled.
  ///
  /// In zh, this message translates to:
  /// **'已取消下载'**
  String get statusDownloadCancelled;

  /// No description provided for @errorDownloadFailed.
  ///
  /// In zh, this message translates to:
  /// **'下载失败，请重新连接设备后重试'**
  String get errorDownloadFailed;

  /// No description provided for @statusDownloadingProgress.
  ///
  /// In zh, this message translates to:
  /// **'正在下载 {percent}% · {received} / {expected} · {title}'**
  String statusDownloadingProgress(
    int percent,
    String received,
    String expected,
    String title,
  );

  /// No description provided for @statusDownloadingUnknownSize.
  ///
  /// In zh, this message translates to:
  /// **'正在下载 · 已收 {received}（大小未知） · {title}'**
  String statusDownloadingUnknownSize(String received, String title);

  /// No description provided for @statusConnectWifiHotspot.
  ///
  /// In zh, this message translates to:
  /// **'请连接 Wi-Fi「{ssid}」，等待网络就绪…'**
  String statusConnectWifiHotspot(String ssid);

  /// No description provided for @statusAutoJoinHotspotFailed.
  ///
  /// In zh, this message translates to:
  /// **'未能自动连接设备热点，请手动加入后点「继续导出」'**
  String get statusAutoJoinHotspotFailed;

  /// No description provided for @errorExportWavConversionPartial.
  ///
  /// In zh, this message translates to:
  /// **'WAV 转码失败，部分文件未通过完整性校验，请重新导出。'**
  String get errorExportWavConversionPartial;

  /// No description provided for @errorExportWavConversionFailed.
  ///
  /// In zh, this message translates to:
  /// **'WAV 转码失败，请重新导出。'**
  String get errorExportWavConversionFailed;

  /// No description provided for @errorExportIntegrityFailed.
  ///
  /// In zh, this message translates to:
  /// **'未通过完整性校验，请重新导出。'**
  String get errorExportIntegrityFailed;

  /// No description provided for @errorExportNoUsableFiles.
  ///
  /// In zh, this message translates to:
  /// **'没有可用的导出文件，请重试'**
  String get errorExportNoUsableFiles;

  /// No description provided for @statusExportDoneNoFiles.
  ///
  /// In zh, this message translates to:
  /// **'导出完成但没有完整文件'**
  String get statusExportDoneNoFiles;

  /// No description provided for @statusExportedFiles.
  ///
  /// In zh, this message translates to:
  /// **'已导出 {count} 个完整文件'**
  String statusExportedFiles(int count);

  /// No description provided for @statusExportedFilesDecrypted.
  ///
  /// In zh, this message translates to:
  /// **'已导出 {count} 个完整文件（已解密）'**
  String statusExportedFilesDecrypted(int count);

  /// No description provided for @statusDeviceRecordingDeleted.
  ///
  /// In zh, this message translates to:
  /// **'已删除设备端录音（本次）'**
  String get statusDeviceRecordingDeleted;

  /// No description provided for @statusDeleteUnconfirmed.
  ///
  /// In zh, this message translates to:
  /// **'删除未确认'**
  String get statusDeleteUnconfirmed;

  /// No description provided for @errorDeleteUnconfirmedReconnect.
  ///
  /// In zh, this message translates to:
  /// **'删除结果未确认，请重连后刷新'**
  String get errorDeleteUnconfirmedReconnect;

  /// No description provided for @errorDeleteUnconfirmedRetry.
  ///
  /// In zh, this message translates to:
  /// **'删除结果未确认，请重试'**
  String get errorDeleteUnconfirmedRetry;

  /// No description provided for @wavCleanupStateCleanupRunning.
  ///
  /// In zh, this message translates to:
  /// **'正在清理 WAV，请稍后重试'**
  String get wavCleanupStateCleanupRunning;

  /// No description provided for @wavCleanupStateRecordingInUse.
  ///
  /// In zh, this message translates to:
  /// **'录音正在使用，请结束后再清理'**
  String get wavCleanupStateRecordingInUse;

  /// No description provided for @wavCleanupStateRecordingPaused.
  ///
  /// In zh, this message translates to:
  /// **'录音已暂停，请结束后再清理'**
  String get wavCleanupStateRecordingPaused;

  /// No description provided for @wavCleanupStateReceivingRecording.
  ///
  /// In zh, this message translates to:
  /// **'正在接收录音，请结束后再清理'**
  String get wavCleanupStateReceivingRecording;

  /// No description provided for @wavCleanupStateStartingRecording.
  ///
  /// In zh, this message translates to:
  /// **'正在开始录音，请稍后重试'**
  String get wavCleanupStateStartingRecording;

  /// No description provided for @wavCleanupStateDeviceRecording.
  ///
  /// In zh, this message translates to:
  /// **'设备正在录音，请结束后再清理'**
  String get wavCleanupStateDeviceRecording;

  /// No description provided for @wavCleanupStatePreparingPlayback.
  ///
  /// In zh, this message translates to:
  /// **'正在准备播放文件，请稍后重试'**
  String get wavCleanupStatePreparingPlayback;

  /// No description provided for @wavCleanupStateSavingRecording.
  ///
  /// In zh, this message translates to:
  /// **'录音正在保存，请稍后重试'**
  String get wavCleanupStateSavingRecording;

  /// No description provided for @wavCleanupStateScanFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法读取本地录音目录，请稍后重试'**
  String get wavCleanupStateScanFailed;

  /// No description provided for @wavCleanupStateOpusProbeFailed.
  ///
  /// In zh, this message translates to:
  /// **'Opus 抽检失败，WAV 已保留'**
  String get wavCleanupStateOpusProbeFailed;

  /// No description provided for @wavCleanupStateDeviceDeleteClaimed.
  ///
  /// In zh, this message translates to:
  /// **'设备端删除待确认，暂不清理'**
  String get wavCleanupStateDeviceDeleteClaimed;

  /// No description provided for @wavCleanupStateSkipBlocked.
  ///
  /// In zh, this message translates to:
  /// **'当前状态不允许清理'**
  String get wavCleanupStateSkipBlocked;

  /// No description provided for @wavCleanupStateSkipNotUniquePair.
  ///
  /// In zh, this message translates to:
  /// **'不是唯一的 WAV + Opus 组合'**
  String get wavCleanupStateSkipNotUniquePair;

  /// No description provided for @wavCleanupStateSkipNotCatalogPath.
  ///
  /// In zh, this message translates to:
  /// **'不是当前本地录音路径'**
  String get wavCleanupStateSkipNotCatalogPath;

  /// No description provided for @wavCleanupStateSkipOpusUnverified.
  ///
  /// In zh, this message translates to:
  /// **'Opus 无法验证'**
  String get wavCleanupStateSkipOpusUnverified;

  /// No description provided for @wavCleanupStateSkipWavHeaderMismatch.
  ///
  /// In zh, this message translates to:
  /// **'WAV 头与 Opus 不匹配'**
  String get wavCleanupStateSkipWavHeaderMismatch;

  /// No description provided for @wavCleanupStateSkipWavSizeMismatch.
  ///
  /// In zh, this message translates to:
  /// **'WAV 与 Opus 大小不匹配'**
  String get wavCleanupStateSkipWavSizeMismatch;

  /// No description provided for @wavCleanupStateSkipOpusNewer.
  ///
  /// In zh, this message translates to:
  /// **'Opus 比 WAV 新'**
  String get wavCleanupStateSkipOpusNewer;

  /// No description provided for @wavCleanupStateSkipChanged.
  ///
  /// In zh, this message translates to:
  /// **'文件已变化'**
  String get wavCleanupStateSkipChanged;

  /// No description provided for @localLibraryTranscriptStoreUnreadable.
  ///
  /// In zh, this message translates to:
  /// **'转写库读取失败，已停止写盘'**
  String get localLibraryTranscriptStoreUnreadable;

  /// No description provided for @localLibraryTempFileCreateFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法创建临时文件'**
  String get localLibraryTempFileCreateFailed;

  /// No description provided for @healthStarting.
  ///
  /// In zh, this message translates to:
  /// **'桥接启动中'**
  String get healthStarting;

  /// No description provided for @healthNextStepWaitStart.
  ///
  /// In zh, this message translates to:
  /// **'等待桥接启动后重试'**
  String get healthNextStepWaitStart;

  /// No description provided for @healthNextStepWaitAutoRetry.
  ///
  /// In zh, this message translates to:
  /// **'等待桥接自动重试，或查看桥接日志'**
  String get healthNextStepWaitAutoRetry;

  /// No description provided for @healthNextStepReinstallDriver.
  ///
  /// In zh, this message translates to:
  /// **'重装驱动后重试'**
  String get healthNextStepReinstallDriver;

  /// No description provided for @healthNextStepCheckPort.
  ///
  /// In zh, this message translates to:
  /// **'确认 17890 端口空闲后重试'**
  String get healthNextStepCheckPort;

  /// No description provided for @healthNextStepReleasePort.
  ///
  /// In zh, this message translates to:
  /// **'释放 17890 端口再试'**
  String get healthNextStepReleasePort;

  /// No description provided for @healthNextStepTcpBindFailed.
  ///
  /// In zh, this message translates to:
  /// **'释放 17890 端口后重试'**
  String get healthNextStepTcpBindFailed;

  /// No description provided for @healthNextStepCheckMic.
  ///
  /// In zh, this message translates to:
  /// **'检查麦克风权限后重试'**
  String get healthNextStepCheckMic;

  /// No description provided for @healthNextStepWaitAutoRecover.
  ///
  /// In zh, this message translates to:
  /// **'等待桥接自动恢复，或查看桥接日志'**
  String get healthNextStepWaitAutoRecover;

  /// No description provided for @healthNextStepReinstallApp.
  ///
  /// In zh, this message translates to:
  /// **'重新安装 App'**
  String get healthNextStepReinstallApp;

  /// No description provided for @healthReasonEngineNotReady.
  ///
  /// In zh, this message translates to:
  /// **'音频引擎未就绪'**
  String get healthReasonEngineNotReady;

  /// No description provided for @healthReasonTcpNotReady.
  ///
  /// In zh, this message translates to:
  /// **'音频通道尚未接通'**
  String get healthReasonTcpNotReady;

  /// No description provided for @healthReasonReadbackNotReady.
  ///
  /// In zh, this message translates to:
  /// **'回读检测未就绪'**
  String get healthReasonReadbackNotReady;

  /// No description provided for @healthReasonTcpBindFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法监听 17890 端口，正在重试'**
  String get healthReasonTcpBindFailed;

  /// No description provided for @healthDetailDriverMissing.
  ///
  /// In zh, this message translates to:
  /// **'未找到虚拟声卡 {name}，请检查驱动'**
  String healthDetailDriverMissing(String name);

  /// No description provided for @healthDetailDeviceIdFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法绑定虚拟声卡 {name}，请重装驱动'**
  String healthDetailDeviceIdFailed(String name);

  /// No description provided for @healthDetailEngineStartFailed.
  ///
  /// In zh, this message translates to:
  /// **'音频引擎启动失败，正在重试'**
  String get healthDetailEngineStartFailed;

  /// No description provided for @healthDetailEngineRestartFailed.
  ///
  /// In zh, this message translates to:
  /// **'音频引擎重启失败，正在重试'**
  String get healthDetailEngineRestartFailed;

  /// No description provided for @healthDetailEngineRecovered.
  ///
  /// In zh, this message translates to:
  /// **'音频引擎已恢复'**
  String get healthDetailEngineRecovered;

  /// No description provided for @healthDetailSpawnFailed.
  ///
  /// In zh, this message translates to:
  /// **'桥接进程启动失败，正在重试'**
  String get healthDetailSpawnFailed;

  /// No description provided for @healthDetailNotBundled.
  ///
  /// In zh, this message translates to:
  /// **'未找到内置桥接程序，请重新安装 App'**
  String get healthDetailNotBundled;

  /// No description provided for @healthDetailHelperExited.
  ///
  /// In zh, this message translates to:
  /// **'桥接进程已退出，正在重试'**
  String get healthDetailHelperExited;

  /// No description provided for @healthDetailTcpConnectFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法连接 App 的音频通道，请检查端口是否被占用'**
  String get healthDetailTcpConnectFailed;

  /// No description provided for @healthDetailTcpBindFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法监听 App 的音频端口 17890，正在自动重试'**
  String get healthDetailTcpBindFailed;

  /// No description provided for @healthDetailMonitorIssue.
  ///
  /// In zh, this message translates to:
  /// **'回读检测未就绪，请检查麦克风权限'**
  String get healthDetailMonitorIssue;

  /// No description provided for @healthDetailReadbackOk.
  ///
  /// In zh, this message translates to:
  /// **'回读正常'**
  String get healthDetailReadbackOk;

  /// No description provided for @healthDetailMonitorInterrupted.
  ///
  /// In zh, this message translates to:
  /// **'回读检测中断，正在恢复'**
  String get healthDetailMonitorInterrupted;

  /// No description provided for @healthDetailOutputSilent.
  ///
  /// In zh, this message translates to:
  /// **'未检测到虚拟麦克风输出，正在恢复'**
  String get healthDetailOutputSilent;

  /// No description provided for @healthDetailOutputReady.
  ///
  /// In zh, this message translates to:
  /// **'输出设备已就绪'**
  String get healthDetailOutputReady;

  /// No description provided for @healthDetailReadbackIdle.
  ///
  /// In zh, this message translates to:
  /// **'回读检测空闲休眠'**
  String get healthDetailReadbackIdle;

  /// No description provided for @healthMicPermissionDetail.
  ///
  /// In zh, this message translates to:
  /// **'麦克风权限未授予，无声检测已停用，请在系统设置中允许 D3200 Bridge 使用麦克风'**
  String get healthMicPermissionDetail;

  /// No description provided for @healthMicPermissionReason.
  ///
  /// In zh, this message translates to:
  /// **'麦克风权限未授予，回读检测受限'**
  String get healthMicPermissionReason;

  /// No description provided for @healthMicPermissionNextStep.
  ///
  /// In zh, this message translates to:
  /// **'在系统设置中允许麦克风'**
  String get healthMicPermissionNextStep;

  /// No description provided for @healthRetryingSuffix.
  ///
  /// In zh, this message translates to:
  /// **'（正在重试）'**
  String get healthRetryingSuffix;

  /// No description provided for @healthLabelStarting.
  ///
  /// In zh, this message translates to:
  /// **'启动中'**
  String get healthLabelStarting;

  /// No description provided for @healthLabelFailed.
  ///
  /// In zh, this message translates to:
  /// **'异常'**
  String get healthLabelFailed;

  /// No description provided for @healthLabelNormalIdle.
  ///
  /// In zh, this message translates to:
  /// **'正常（空闲）'**
  String get healthLabelNormalIdle;

  /// No description provided for @healthLabelNormal.
  ///
  /// In zh, this message translates to:
  /// **'正常'**
  String get healthLabelNormal;

  /// No description provided for @healthLabelNormalLimited.
  ///
  /// In zh, this message translates to:
  /// **'正常（受限）'**
  String get healthLabelNormalLimited;

  /// No description provided for @healthLabelNotReady.
  ///
  /// In zh, this message translates to:
  /// **'未就绪'**
  String get healthLabelNotReady;

  /// No description provided for @healthAxisUnknown.
  ///
  /// In zh, this message translates to:
  /// **'未确认'**
  String get healthAxisUnknown;

  /// No description provided for @healthAxisDegraded.
  ///
  /// In zh, this message translates to:
  /// **'受限'**
  String get healthAxisDegraded;

  /// No description provided for @healthAxisIdle.
  ///
  /// In zh, this message translates to:
  /// **'空闲'**
  String get healthAxisIdle;

  /// No description provided for @healthAxisSummary.
  ///
  /// In zh, this message translates to:
  /// **'引擎：{engine} · 链路：{link} · 回读：{readback}'**
  String healthAxisSummary(String engine, String link, String readback);

  /// No description provided for @noticeRecordingDisconnectedTitle.
  ///
  /// In zh, this message translates to:
  /// **'录音已断开'**
  String get noticeRecordingDisconnectedTitle;

  /// No description provided for @noticeRecordingDisconnectedBody.
  ///
  /// In zh, this message translates to:
  /// **'设备连接中断，本次录音已结束。'**
  String get noticeRecordingDisconnectedBody;

  /// No description provided for @noticeLowBatteryTitle.
  ///
  /// In zh, this message translates to:
  /// **'录音豆电量低'**
  String get noticeLowBatteryTitle;

  /// No description provided for @noticeLowBatteryBody.
  ///
  /// In zh, this message translates to:
  /// **'请尽快充电，避免录音中断。'**
  String get noticeLowBatteryBody;

  /// Runtime in-app alert title for AppNotificationKind.bridgeUnhealthy (default copy in system_notification.dart).
  ///
  /// In zh, this message translates to:
  /// **'桥接未就绪'**
  String get noticeBridgeUnhealthyTitle;

  /// No description provided for @noticeBridgeUnhealthyBody.
  ///
  /// In zh, this message translates to:
  /// **'虚拟麦克风暂时无法送出声音，请打开设置查看原因。'**
  String get noticeBridgeUnhealthyBody;

  /// No description provided for @noticeTranscriptionDoneTitle.
  ///
  /// In zh, this message translates to:
  /// **'转写完成'**
  String get noticeTranscriptionDoneTitle;

  /// No description provided for @noticeTranscriptionDoneBody.
  ///
  /// In zh, this message translates to:
  /// **'后台转写已生成结果，可在本地库查看。'**
  String get noticeTranscriptionDoneBody;

  /// No description provided for @diagHeaderTitle.
  ///
  /// In zh, this message translates to:
  /// **'# 诊断信息'**
  String get diagHeaderTitle;

  /// No description provided for @diagHeaderGeneratedAt.
  ///
  /// In zh, this message translates to:
  /// **'- 生成时间: {time}'**
  String diagHeaderGeneratedAt(String time);

  /// No description provided for @diagHeaderSystem.
  ///
  /// In zh, this message translates to:
  /// **'- 系统: {system}'**
  String diagHeaderSystem(String system);

  /// No description provided for @diagHeaderLogLimit.
  ///
  /// In zh, this message translates to:
  /// **'- 日志上限: {lines} 行 / {bytes} 字节（每份）'**
  String diagHeaderLogLimit(int lines, int bytes);

  /// No description provided for @diagSectionStartup.
  ///
  /// In zh, this message translates to:
  /// **'## 启动耗时'**
  String get diagSectionStartup;

  /// No description provided for @diagSectionAudioInput.
  ///
  /// In zh, this message translates to:
  /// **'## 音频输入'**
  String get diagSectionAudioInput;

  /// No description provided for @diagSectionBridgeLog.
  ///
  /// In zh, this message translates to:
  /// **'## 桥接日志'**
  String get diagSectionBridgeLog;

  /// No description provided for @diagSectionAsrLog.
  ///
  /// In zh, this message translates to:
  /// **'## ASR 日志'**
  String get diagSectionAsrLog;

  /// No description provided for @diagLogMissing.
  ///
  /// In zh, this message translates to:
  /// **'(文件不存在)'**
  String get diagLogMissing;

  /// No description provided for @diagLogEmpty.
  ///
  /// In zh, this message translates to:
  /// **'(空)'**
  String get diagLogEmpty;

  /// No description provided for @diagLogUnreadable.
  ///
  /// In zh, this message translates to:
  /// **'(日志不可读)'**
  String get diagLogUnreadable;

  /// No description provided for @diagStartupNoRecords.
  ///
  /// In zh, this message translates to:
  /// **'(无 [Startup] 记录)'**
  String get diagStartupNoRecords;

  /// No description provided for @diagAudioSnapshotUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'(音频输入快照不可用)'**
  String get diagAudioSnapshotUnavailable;

  /// No description provided for @diagRedactedPassword.
  ///
  /// In zh, this message translates to:
  /// **'密码=<redacted>'**
  String get diagRedactedPassword;

  /// No description provided for @diagWriteFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法写入诊断包：{error}'**
  String diagWriteFailed(String error);

  /// No description provided for @loginItemLabelEnabled.
  ///
  /// In zh, this message translates to:
  /// **'已开启'**
  String get loginItemLabelEnabled;

  /// No description provided for @loginItemLabelRequiresApproval.
  ///
  /// In zh, this message translates to:
  /// **'已注册，等待系统允许'**
  String get loginItemLabelRequiresApproval;

  /// No description provided for @loginItemLabelNotRegistered.
  ///
  /// In zh, this message translates to:
  /// **'未开启'**
  String get loginItemLabelNotRegistered;

  /// No description provided for @loginItemLabelUnsupported.
  ///
  /// In zh, this message translates to:
  /// **'当前环境不支持自动设置'**
  String get loginItemLabelUnsupported;

  /// No description provided for @loginItemLabelError.
  ///
  /// In zh, this message translates to:
  /// **'登录项状态异常'**
  String get loginItemLabelError;

  /// No description provided for @inputGuardPausedTitle.
  ///
  /// In zh, this message translates to:
  /// **'默认输入守护已暂停'**
  String get inputGuardPausedTitle;

  /// No description provided for @inputGuardPausedBody.
  ///
  /// In zh, this message translates to:
  /// **'检测到默认输入被反复切换，自动切回已暂停 60 秒。可在设置中关闭「自动切回默认输入」。'**
  String get inputGuardPausedBody;

  /// No description provided for @asrLocalTranscriptionDoneBody.
  ///
  /// In zh, this message translates to:
  /// **'{name} 已完成（耗时 {elapsed}）'**
  String asrLocalTranscriptionDoneBody(String name, String elapsed);

  /// No description provided for @asrLocalElapsedSeconds.
  ///
  /// In zh, this message translates to:
  /// **'{seconds} 秒'**
  String asrLocalElapsedSeconds(int seconds);

  /// No description provided for @asrLocalElapsedMinutesSeconds.
  ///
  /// In zh, this message translates to:
  /// **'{minutes} 分 {seconds} 秒'**
  String asrLocalElapsedMinutesSeconds(int minutes, int seconds);

  /// No description provided for @asrLocalDone.
  ///
  /// In zh, this message translates to:
  /// **'已转写文字稿'**
  String get asrLocalDone;

  /// No description provided for @asrLocalMissingOpus.
  ///
  /// In zh, this message translates to:
  /// **'缺少原始 .opus（.ogg 只是播放副本）'**
  String get asrLocalMissingOpus;

  /// No description provided for @asrLocalUnsupportedFormat.
  ///
  /// In zh, this message translates to:
  /// **'不支持的文件格式'**
  String get asrLocalUnsupportedFormat;

  /// No description provided for @asrLocalNotWav.
  ///
  /// In zh, this message translates to:
  /// **'不是可识别的 WAV 文件'**
  String get asrLocalNotWav;

  /// No description provided for @asrLocalUnsupportedWav.
  ///
  /// In zh, this message translates to:
  /// **'WAV 格式不受支持（需要 PCM16 单声道 16 kHz 或 48 kHz）'**
  String get asrLocalUnsupportedWav;

  /// No description provided for @asrLocalWavNoAudio.
  ///
  /// In zh, this message translates to:
  /// **'WAV 没有音频数据'**
  String get asrLocalWavNoAudio;

  /// No description provided for @asrLocalRawOpusRequired.
  ///
  /// In zh, this message translates to:
  /// **'需要原始 Opus 帧'**
  String get asrLocalRawOpusRequired;

  /// No description provided for @asrLocalOpusDecodeFailed.
  ///
  /// In zh, this message translates to:
  /// **'Opus 解码失败'**
  String get asrLocalOpusDecodeFailed;

  /// No description provided for @asrLocalFileChanged.
  ///
  /// In zh, this message translates to:
  /// **'文件在转写期间发生变化'**
  String get asrLocalFileChanged;

  /// No description provided for @asrLocalFileUnreadable.
  ///
  /// In zh, this message translates to:
  /// **'无法读取录音文件'**
  String get asrLocalFileUnreadable;

  /// No description provided for @asrSecretBackendKeychain.
  ///
  /// In zh, this message translates to:
  /// **'macOS Keychain'**
  String get asrSecretBackendKeychain;

  /// No description provided for @asrSecretBackendFile.
  ///
  /// In zh, this message translates to:
  /// **'App 容器内 0600 文件'**
  String get asrSecretBackendFile;

  /// No description provided for @asrSecretBackendMemory.
  ///
  /// In zh, this message translates to:
  /// **'本次运行内存'**
  String get asrSecretBackendMemory;

  /// No description provided for @asrSecretBackendFallback.
  ///
  /// In zh, this message translates to:
  /// **'密钥后端'**
  String get asrSecretBackendFallback;

  /// No description provided for @asrSecretKeychainOnlyMacos.
  ///
  /// In zh, this message translates to:
  /// **'Keychain 仅在 macOS 可用'**
  String get asrSecretKeychainOnlyMacos;

  /// No description provided for @asrSecretKeychainUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'Keychain 不可用'**
  String get asrSecretKeychainUnavailable;

  /// No description provided for @asrSecretKeychainUnavailableStatus.
  ///
  /// In zh, this message translates to:
  /// **'Keychain 不可用（OSStatus {status}）'**
  String asrSecretKeychainUnavailableStatus(int status);

  /// No description provided for @asrSecretKeychainProbeTimeout.
  ///
  /// In zh, this message translates to:
  /// **'Keychain 探测超时（3 s）'**
  String get asrSecretKeychainProbeTimeout;

  /// No description provided for @asrSecretKeychainChannelMissing.
  ///
  /// In zh, this message translates to:
  /// **'Keychain 通道未注册'**
  String get asrSecretKeychainChannelMissing;

  /// No description provided for @asrSecretKeychainProbeFailed.
  ///
  /// In zh, this message translates to:
  /// **'Keychain 探测失败'**
  String get asrSecretKeychainProbeFailed;

  /// No description provided for @asrSecretKeychainProbeFailedWithError.
  ///
  /// In zh, this message translates to:
  /// **'Keychain 探测失败：{error}'**
  String asrSecretKeychainProbeFailedWithError(String error);

  /// No description provided for @asrSecretFileChmodFailed.
  ///
  /// In zh, this message translates to:
  /// **'App 容器内密钥文件无法设置为 0600'**
  String get asrSecretFileChmodFailed;

  /// No description provided for @asrSecretFileUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'App 容器内密钥文件不可用：{error}'**
  String asrSecretFileUnavailable(String error);

  /// No description provided for @asrSecretKeyStateUnconfirmed.
  ///
  /// In zh, this message translates to:
  /// **'API Key 状态待确认，请重新保存设置'**
  String get asrSecretKeyStateUnconfirmed;

  /// No description provided for @asrSecretPendingSaveRequiresKey.
  ///
  /// In zh, this message translates to:
  /// **'上次 ASR 保存未完成，请重新填写 API Key 或清除后重试'**
  String get asrSecretPendingSaveRequiresKey;

  /// No description provided for @asrSecretKeySaveUnconfirmed.
  ///
  /// In zh, this message translates to:
  /// **'API Key 保存状态待确认，请重试'**
  String get asrSecretKeySaveUnconfirmed;

  /// No description provided for @asrErrorJournalClearFailed.
  ///
  /// In zh, this message translates to:
  /// **'配置已保存，但保存状态未清理，请重试'**
  String get asrErrorJournalClearFailed;

  /// No description provided for @asrSecretClearTargetUnknown.
  ///
  /// In zh, this message translates to:
  /// **'无法确认要清除的密钥后端，请重新填写 API Key'**
  String get asrSecretClearTargetUnknown;

  /// No description provided for @asrHealthNotConfigured.
  ///
  /// In zh, this message translates to:
  /// **'未配置 ASR 服务地址'**
  String get asrHealthNotConfigured;

  /// No description provided for @asrHealthInvalidUrl.
  ///
  /// In zh, this message translates to:
  /// **'ASR 服务地址无效（仅支持 http/https/ws/wss）'**
  String get asrHealthInvalidUrl;

  /// No description provided for @asrTestBusy.
  ///
  /// In zh, this message translates to:
  /// **'已有一次实测在进行中，请等待它结束'**
  String get asrTestBusy;

  /// No description provided for @asrErrorInvalidUrl.
  ///
  /// In zh, this message translates to:
  /// **'服务地址无效：仅支持 http/https/ws/wss，且不能包含账号、查询参数或片段'**
  String get asrErrorInvalidUrl;

  /// No description provided for @asrTestNewAddressNeedsKey.
  ///
  /// In zh, this message translates to:
  /// **'这是尚未保存的新地址：请填写该服务的 API Key（已保存的 Key 不会发往其他地址）'**
  String get asrTestNewAddressNeedsKey;

  /// No description provided for @asrTestRequestFailed.
  ///
  /// In zh, this message translates to:
  /// **'ASR 服务请求失败，请检查服务地址与网络'**
  String get asrTestRequestFailed;

  /// No description provided for @asrTestEmptyText.
  ///
  /// In zh, this message translates to:
  /// **'服务返回 200，但没有可识别的文本'**
  String get asrTestEmptyText;

  /// No description provided for @asrTestNotText.
  ///
  /// In zh, this message translates to:
  /// **'服务返回 200，但内容不是转写文本（可能是错误信息）；请检查服务地址与模型'**
  String get asrTestNotText;

  /// No description provided for @asrTestSuccess.
  ///
  /// In zh, this message translates to:
  /// **'服务接受上传并返回了文本；这只证明批量上传可转写，流式模式仍需真实录音验证'**
  String get asrTestSuccess;

  /// No description provided for @asrTestAuthFailed.
  ///
  /// In zh, this message translates to:
  /// **'鉴权失败（HTTP {status}）：请检查 API Key 是否属于该服务'**
  String asrTestAuthFailed(String status);

  /// No description provided for @asrTestHttp400.
  ///
  /// In zh, this message translates to:
  /// **'HTTP 400：模型名或参数不被接受，请检查模型、语言与音频格式'**
  String get asrTestHttp400;

  /// No description provided for @asrTestHttp404.
  ///
  /// In zh, this message translates to:
  /// **'HTTP 404：端点不存在；服务地址不要带 /v1，填写服务根地址即可'**
  String get asrTestHttp404;

  /// No description provided for @asrTestHttp413.
  ///
  /// In zh, this message translates to:
  /// **'HTTP 413：测试音频体积被服务拒绝'**
  String get asrTestHttp413;

  /// No description provided for @asrTestHttp415.
  ///
  /// In zh, this message translates to:
  /// **'HTTP 415：服务不接受 WAV 上传格式'**
  String get asrTestHttp415;

  /// No description provided for @asrTestHttp422.
  ///
  /// In zh, this message translates to:
  /// **'HTTP 422：请求参数不被接受，请检查模型与语言'**
  String get asrTestHttp422;

  /// No description provided for @asrTestHttp429.
  ///
  /// In zh, this message translates to:
  /// **'HTTP 429：请求被限流，请稍后再试'**
  String get asrTestHttp429;

  /// No description provided for @asrTestHttpServerError.
  ///
  /// In zh, this message translates to:
  /// **'HTTP {code}：服务端内部错误，请查看服务日志'**
  String asrTestHttpServerError(int code);

  /// No description provided for @asrTestHttpRejected.
  ///
  /// In zh, this message translates to:
  /// **'HTTP {code}：服务拒绝了这次上传'**
  String asrTestHttpRejected(String code);

  /// No description provided for @asrTestTimeout.
  ///
  /// In zh, this message translates to:
  /// **'请求超时（{timeoutMs} ms）：服务无响应，或模型首次加载较慢'**
  String asrTestTimeout(int timeoutMs);

  /// No description provided for @asrErrorInvalidKeyNotSaved.
  ///
  /// In zh, this message translates to:
  /// **'{message}；配置未保存'**
  String asrErrorInvalidKeyNotSaved(String message);

  /// No description provided for @asrSecretUnsupportedBackend.
  ///
  /// In zh, this message translates to:
  /// **'不支持的 API Key 存储（{backend}）；请重新填写 API Key'**
  String asrSecretUnsupportedBackend(String backend);

  /// No description provided for @asrSecretUnsupportedBackendClear.
  ///
  /// In zh, this message translates to:
  /// **'不支持的 API Key 存储（{backend}）；无法清除，请重新填写 API Key'**
  String asrSecretUnsupportedBackendClear(String backend);

  /// No description provided for @asrSecretUnsupportedBackendSettings.
  ///
  /// In zh, this message translates to:
  /// **'不支持的 API Key 存储（{backend}）；请在设置中重新填写'**
  String asrSecretUnsupportedBackendSettings(String backend);

  /// No description provided for @asrSecretJournalMarkFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法记录 API Key 保存状态，配置未保存；请重试'**
  String get asrSecretJournalMarkFailed;

  /// No description provided for @asrErrorSaveFailedPending.
  ///
  /// In zh, this message translates to:
  /// **'配置保存失败：{error}；{pending}'**
  String asrErrorSaveFailedPending(String error, String pending);

  /// No description provided for @asrErrorSaveFailed.
  ///
  /// In zh, this message translates to:
  /// **'配置保存失败：{error}，请重试'**
  String asrErrorSaveFailed(String error);

  /// No description provided for @asrErrorSaveFailedJournal.
  ///
  /// In zh, this message translates to:
  /// **'配置保存失败：{error}；保存状态未能清理，请重试'**
  String asrErrorSaveFailedJournal(String error);

  /// No description provided for @asrServiceSavedKeyFile.
  ///
  /// In zh, this message translates to:
  /// **'已保存。Keychain 不可用，API Key 已保存到 App 容器内的 0600 文件（仅当前用户可读），重启后无需重新填写。'**
  String get asrServiceSavedKeyFile;

  /// No description provided for @asrServiceSavedKeyMemory.
  ///
  /// In zh, this message translates to:
  /// **'已保存。Keychain 与容器文件均不可用，API Key 仅保存在本次运行内存，重启后需重新填写。'**
  String get asrServiceSavedKeyMemory;

  /// No description provided for @asrServiceSavedKeyKeychain.
  ///
  /// In zh, this message translates to:
  /// **'已保存，API Key 已存入 Keychain。'**
  String get asrServiceSavedKeyKeychain;

  /// No description provided for @asrServiceSavedKeyCleared.
  ///
  /// In zh, this message translates to:
  /// **'已保存，已清除 API Key（{backend}）。'**
  String asrServiceSavedKeyCleared(String backend);

  /// No description provided for @asrServiceSaved.
  ///
  /// In zh, this message translates to:
  /// **'已保存。'**
  String get asrServiceSaved;

  /// No description provided for @asrServiceSavedNeedsUrl.
  ///
  /// In zh, this message translates to:
  /// **'已保存；填写服务地址后即可开启在线转写。'**
  String get asrServiceSavedNeedsUrl;

  /// No description provided for @asrHealthChecking.
  ///
  /// In zh, this message translates to:
  /// **'正在检查 ASR 服务…'**
  String get asrHealthChecking;

  /// No description provided for @asrHealthAvailable.
  ///
  /// In zh, this message translates to:
  /// **'ASR 服务可用（{transport}）'**
  String asrHealthAvailable(String transport);

  /// No description provided for @asrHealthCheckFailed.
  ///
  /// In zh, this message translates to:
  /// **'ASR 服务检查失败：{error}'**
  String asrHealthCheckFailed(String error);

  /// No description provided for @asrHealthConnecting.
  ///
  /// In zh, this message translates to:
  /// **'正在连接 ASR 服务…'**
  String get asrHealthConnecting;

  /// No description provided for @asrHealthStreamInterruptedBatch.
  ///
  /// In zh, this message translates to:
  /// **'流式会话已中断，后续录音改用批量模式'**
  String get asrHealthStreamInterruptedBatch;

  /// No description provided for @asrHealthAuthFailedHttp.
  ///
  /// In zh, this message translates to:
  /// **'ASR 服务鉴权失败（HTTP {status}）'**
  String asrHealthAuthFailedHttp(int status);

  /// No description provided for @asrHealthNoResponse.
  ///
  /// In zh, this message translates to:
  /// **'无响应'**
  String get asrHealthNoResponse;

  /// No description provided for @asrHealthUnavailableWithReason.
  ///
  /// In zh, this message translates to:
  /// **'ASR 服务不可用（{reason}）'**
  String asrHealthUnavailableWithReason(String reason);

  /// No description provided for @asrHealthReasonsJoin.
  ///
  /// In zh, this message translates to:
  /// **'{first}；{second}'**
  String asrHealthReasonsJoin(String first, String second);

  /// No description provided for @asrHealthBatchNote.
  ///
  /// In zh, this message translates to:
  /// **'批量模式仅验证连通/鉴权，未验证上传转写'**
  String get asrHealthBatchNote;

  /// No description provided for @asrHealthStreamProbeSkipped.
  ///
  /// In zh, this message translates to:
  /// **'录音进行中，跳过 WebSocket 探测；流式传输未验证'**
  String get asrHealthStreamProbeSkipped;

  /// No description provided for @asrHealthWsAuthFailed.
  ///
  /// In zh, this message translates to:
  /// **'ASR WebSocket 鉴权失败（HTTP {status}）；请检查 API Key 或改用批量模式'**
  String asrHealthWsAuthFailed(String status);

  /// No description provided for @asrSecretUnavailableMemory.
  ///
  /// In zh, this message translates to:
  /// **'API Key 不可用（{backend}）：Key 只存在于进程内存，重启后已丢失；请在设置中重新填写'**
  String asrSecretUnavailableMemory(String backend);

  /// No description provided for @asrSecretUnavailableWithReason.
  ///
  /// In zh, this message translates to:
  /// **'API Key 不可用（{backend}：{reason}）；请在设置中重新填写'**
  String asrSecretUnavailableWithReason(String backend, String reason);

  /// No description provided for @asrSecretUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'API Key 不可用（{backend}）；请在设置中重新填写'**
  String asrSecretUnavailable(String backend);

  /// No description provided for @asrSecretProbeUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'不可用'**
  String get asrSecretProbeUnavailable;

  /// No description provided for @asrSecretProbeReasonWithStatus.
  ///
  /// In zh, this message translates to:
  /// **'{reason}（OSStatus {status}）'**
  String asrSecretProbeReasonWithStatus(String reason, int status);

  /// No description provided for @asrHealthReady.
  ///
  /// In zh, this message translates to:
  /// **'ASR 服务已就绪（{transport}）'**
  String asrHealthReady(String transport);

  /// No description provided for @asrHealthStreamFallbackBatch.
  ///
  /// In zh, this message translates to:
  /// **'流式不可用，已降级为批量模式'**
  String get asrHealthStreamFallbackBatch;

  /// No description provided for @asrHealthStopped.
  ///
  /// In zh, this message translates to:
  /// **'在线转写已停止'**
  String get asrHealthStopped;

  /// No description provided for @asrHealthNotEnabled.
  ///
  /// In zh, this message translates to:
  /// **'未启用在线转写'**
  String get asrHealthNotEnabled;

  /// No description provided for @asrHealthReconnecting.
  ///
  /// In zh, this message translates to:
  /// **'配置已更新，正在重新连接 ASR 服务…'**
  String get asrHealthReconnecting;

  /// No description provided for @asrHealthStreamDowngraded.
  ///
  /// In zh, this message translates to:
  /// **'流式不可用（{message}），已降级为批量；批量上传转写尚未验证'**
  String asrHealthStreamDowngraded(String message);

  /// No description provided for @asrHealthWsHandshakeFallback.
  ///
  /// In zh, this message translates to:
  /// **'ASR WebSocket 握手失败：{message}；服务可能只提供批量接口，请改用批量模式'**
  String asrHealthWsHandshakeFallback(String message);

  /// No description provided for @asrHealthAuthFailedCode.
  ///
  /// In zh, this message translates to:
  /// **'ASR 鉴权失败（{code}）'**
  String asrHealthAuthFailedCode(String code);

  /// No description provided for @asrHealthReconnectExhausted.
  ///
  /// In zh, this message translates to:
  /// **'ASR 连接中断，重连 {attempts} 次失败'**
  String asrHealthReconnectExhausted(int attempts);

  /// No description provided for @asrHealthReconnectingAttempt.
  ///
  /// In zh, this message translates to:
  /// **'ASR 连接中断，正在重连（{attempt}/{maxAttempts}）…'**
  String asrHealthReconnectingAttempt(int attempt, int maxAttempts);

  /// No description provided for @asrSecretInvalidKeyFormat.
  ///
  /// In zh, this message translates to:
  /// **'API Key 格式无效：不能包含空格、换行或非 ASCII 字符，请重新输入'**
  String get asrSecretInvalidKeyFormat;

  /// No description provided for @asrSecretInvalidStoredKey.
  ///
  /// In zh, this message translates to:
  /// **'已保存的 API Key 格式无效：包含不可用于请求头的字符，请重新输入 API Key'**
  String get asrSecretInvalidStoredKey;

  /// No description provided for @asrErrorTimeoutOpen.
  ///
  /// In zh, this message translates to:
  /// **'ASR 服务连接超时'**
  String get asrErrorTimeoutOpen;

  /// No description provided for @asrErrorTimeoutRequest.
  ///
  /// In zh, this message translates to:
  /// **'ASR 批量请求超时'**
  String get asrErrorTimeoutRequest;

  /// No description provided for @asrErrorTimeoutResponse.
  ///
  /// In zh, this message translates to:
  /// **'ASR 服务响应超时'**
  String get asrErrorTimeoutResponse;

  /// No description provided for @asrErrorTimeoutBody.
  ///
  /// In zh, this message translates to:
  /// **'ASR 服务响应读取超时'**
  String get asrErrorTimeoutBody;

  /// No description provided for @asrErrorBatchHttpStatus.
  ///
  /// In zh, this message translates to:
  /// **'ASR 批量请求返回 HTTP {status}'**
  String asrErrorBatchHttpStatus(int status);

  /// No description provided for @asrErrorHttpClientClosed.
  ///
  /// In zh, this message translates to:
  /// **'ASR HTTP 客户端已关闭'**
  String get asrErrorHttpClientClosed;

  /// No description provided for @asrErrorResponseTooLarge.
  ///
  /// In zh, this message translates to:
  /// **'ASR 服务响应过大'**
  String get asrErrorResponseTooLarge;

  /// No description provided for @asrErrorResponseClosedEarly.
  ///
  /// In zh, this message translates to:
  /// **'ASR 服务响应读取失败：连接提前关闭'**
  String get asrErrorResponseClosedEarly;

  /// No description provided for @asrErrorConnectFailed.
  ///
  /// In zh, this message translates to:
  /// **'ASR 服务连接失败：{error}'**
  String asrErrorConnectFailed(String error);

  /// No description provided for @asrErrorCannotConnect.
  ///
  /// In zh, this message translates to:
  /// **'无法连接 ASR 服务：{error}'**
  String asrErrorCannotConnect(String error);

  /// No description provided for @asrErrorHttpError.
  ///
  /// In zh, this message translates to:
  /// **'ASR 服务 HTTP 错误：{error}'**
  String asrErrorHttpError(String error);

  /// No description provided for @asrErrorBatchRequestFailed.
  ///
  /// In zh, this message translates to:
  /// **'ASR 批量请求失败：{error}'**
  String asrErrorBatchRequestFailed(String error);

  /// No description provided for @asrErrorResponseFailed.
  ///
  /// In zh, this message translates to:
  /// **'ASR 服务响应失败：{error}'**
  String asrErrorResponseFailed(String error);

  /// No description provided for @asrErrorResponseInterrupted.
  ///
  /// In zh, this message translates to:
  /// **'ASR 服务响应中断：{error}'**
  String asrErrorResponseInterrupted(String error);

  /// No description provided for @asrErrorResponseReadFailed.
  ///
  /// In zh, this message translates to:
  /// **'ASR 服务响应读取失败：{error}'**
  String asrErrorResponseReadFailed(String error);

  /// No description provided for @asrErrorWsHandshakeHttp.
  ///
  /// In zh, this message translates to:
  /// **'ASR WebSocket 握手返回 HTTP {code}'**
  String asrErrorWsHandshakeHttp(int code);

  /// No description provided for @asrErrorWsHandshakeTimeout.
  ///
  /// In zh, this message translates to:
  /// **'ASR WebSocket 握手超时'**
  String get asrErrorWsHandshakeTimeout;

  /// No description provided for @asrErrorWsCannotConnect.
  ///
  /// In zh, this message translates to:
  /// **'无法连接 ASR WebSocket：{error}'**
  String asrErrorWsCannotConnect(String error);

  /// No description provided for @asrErrorWsHandshakeFailed.
  ///
  /// In zh, this message translates to:
  /// **'ASR WebSocket 握手失败：{error}'**
  String asrErrorWsHandshakeFailed(String error);

  /// No description provided for @bleErrorGeneric.
  ///
  /// In zh, this message translates to:
  /// **'设备通信中断，请重新连接'**
  String get bleErrorGeneric;

  /// No description provided for @bleErrorRetryAction.
  ///
  /// In zh, this message translates to:
  /// **'请重试或重新连接设备。'**
  String get bleErrorRetryAction;

  /// No description provided for @bleErrorUnsupported.
  ///
  /// In zh, this message translates to:
  /// **'此设备不支持蓝牙低功耗（BLE）。'**
  String get bleErrorUnsupported;

  /// No description provided for @bleErrorPermissionDeniedMacos.
  ///
  /// In zh, this message translates to:
  /// **'D3200 Bridge 未获得蓝牙权限。\n系统设置 → 隐私与安全性 → 蓝牙 → 启用本应用后重试。'**
  String get bleErrorPermissionDeniedMacos;

  /// No description provided for @bleErrorPermissionDenied.
  ///
  /// In zh, this message translates to:
  /// **'蓝牙权限被拒绝。请允许 D3200 Bridge 使用蓝牙后重试。'**
  String get bleErrorPermissionDenied;

  /// No description provided for @bleErrorUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'此设备上蓝牙不可用。'**
  String get bleErrorUnavailable;

  /// No description provided for @bleErrorAdapterOff.
  ///
  /// In zh, this message translates to:
  /// **'应用检测到蓝牙似乎已关闭。\n请在控制中心确认蓝牙已开启，然后重新扫描。\n若仍卡住：完全退出应用后重开（macOS 权限提示）。'**
  String get bleErrorAdapterOff;

  /// No description provided for @bleErrorNotReady.
  ///
  /// In zh, this message translates to:
  /// **'蓝牙未就绪（状态：{state}）。'**
  String bleErrorNotReady(String state);

  /// No description provided for @bleErrorConnectCancelled.
  ///
  /// In zh, this message translates to:
  /// **'连接已取消'**
  String get bleErrorConnectCancelled;

  /// No description provided for @bleErrorConnectInProgress.
  ///
  /// In zh, this message translates to:
  /// **'连接进行中，请稍候'**
  String get bleErrorConnectInProgress;

  /// No description provided for @bleErrorGattDisconnected.
  ///
  /// In zh, this message translates to:
  /// **'建立 GATT 时连接中断。\n请将录音豆靠近电脑并保持唤醒，然后重试。\n提示：先关闭占用设备的其他应用（如飞书）再试。'**
  String get bleErrorGattDisconnected;

  /// No description provided for @bleErrorConnectTimeout.
  ///
  /// In zh, this message translates to:
  /// **'连接超时。请靠近设备后重试。'**
  String get bleErrorConnectTimeout;

  /// No description provided for @bleErrorWriteExportFailed.
  ///
  /// In zh, this message translates to:
  /// **'写入 BLE 导出失败: {error}'**
  String bleErrorWriteExportFailed(String error);

  /// No description provided for @bleErrorDecryptUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'无法解密文件 {fileId} 的数据（文件密钥不可用），已放弃本次下载。'**
  String bleErrorDecryptUnavailable(int fileId);

  /// No description provided for @bleErrorSliceDecryptFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法解密切片 {seq}（文件 {fileId}），已放弃本次下载。'**
  String bleErrorSliceDecryptFailed(int seq, int fileId);

  /// No description provided for @bleErrorPlaintextFrameInvalid.
  ///
  /// In zh, this message translates to:
  /// **'设备返回了未加密的数据，但切片 {seq} 不是明文音频帧，已放弃本次下载。'**
  String bleErrorPlaintextFrameInvalid(int seq);

  /// No description provided for @bleErrorSliceConflict.
  ///
  /// In zh, this message translates to:
  /// **'切片 {seq} 与已接收的内容不一致（文件 {fileId}），已放弃本次下载。'**
  String bleErrorSliceConflict(int seq, int fileId);

  /// No description provided for @bleErrorMissingFileHead.
  ///
  /// In zh, this message translates to:
  /// **'设备未返回文件 {fileId} 的文件头，已放弃本次下载。'**
  String bleErrorMissingFileHead(int fileId);

  /// No description provided for @bleErrorNoFileHead.
  ///
  /// In zh, this message translates to:
  /// **'未收到文件 {fileId} 的文件头。'**
  String bleErrorNoFileHead(int fileId);

  /// No description provided for @bleErrorUnexpectedFile.
  ///
  /// In zh, this message translates to:
  /// **'设备返回了其他文件 ({headId}) 的数据，而不是 {requestedId}。请在录音结束后重试。'**
  String bleErrorUnexpectedFile(int headId, int requestedId);

  /// No description provided for @bleErrorPublishFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法保存录音文件，原有文件未受影响。请重试。'**
  String get bleErrorPublishFailed;

  /// No description provided for @bleErrorChannelClosed.
  ///
  /// In zh, this message translates to:
  /// **'写入通道已关闭'**
  String get bleErrorChannelClosed;

  /// No description provided for @realtimeReceiving.
  ///
  /// In zh, this message translates to:
  /// **'实时接收 {kb} KB'**
  String realtimeReceiving(String kb);

  /// No description provided for @realtimeTransferring.
  ///
  /// In zh, this message translates to:
  /// **'实时传输中…'**
  String get realtimeTransferring;

  /// No description provided for @realtimeStartFailed.
  ///
  /// In zh, this message translates to:
  /// **'实时传输启动失败'**
  String get realtimeStartFailed;

  /// No description provided for @realtimeRequestRejected.
  ///
  /// In zh, this message translates to:
  /// **'设备拒绝了实时传输请求'**
  String get realtimeRequestRejected;

  /// No description provided for @realtimeFileIncomplete.
  ///
  /// In zh, this message translates to:
  /// **'实时文件不完整'**
  String get realtimeFileIncomplete;

  /// No description provided for @realtimeTakeSuperseded.
  ///
  /// In zh, this message translates to:
  /// **'实时文件已被新录音接替'**
  String get realtimeTakeSuperseded;

  /// No description provided for @realtimeReceivePaused.
  ///
  /// In zh, this message translates to:
  /// **'已暂停接收'**
  String get realtimeReceivePaused;

  /// No description provided for @realtimeFileSaved.
  ///
  /// In zh, this message translates to:
  /// **'实时文件已保存'**
  String get realtimeFileSaved;

  /// No description provided for @realtimeQuarantineFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法隔离旧录音文件 {path}'**
  String realtimeQuarantineFailed(String path);

  /// No description provided for @realtimeQuarantineTargetExists.
  ///
  /// In zh, this message translates to:
  /// **'隔离目标已存在'**
  String get realtimeQuarantineTargetExists;

  /// No description provided for @wifiErrorSoftApTimeout.
  ///
  /// In zh, this message translates to:
  /// **'设备热点没有就绪，请重新开始导出。'**
  String get wifiErrorSoftApTimeout;

  /// No description provided for @wifiErrorLinkLost.
  ///
  /// In zh, this message translates to:
  /// **'与设备的连接已断开，导出没有完成。请确认设备热点仍可连接后重新导出。'**
  String get wifiErrorLinkLost;

  /// No description provided for @wifiErrorGeneric.
  ///
  /// In zh, this message translates to:
  /// **'导出失败。请保持设备靠近电脑后重新导出。'**
  String get wifiErrorGeneric;

  /// No description provided for @wifiErrorTimeout.
  ///
  /// In zh, this message translates to:
  /// **'导出超时。请确认设备热点仍可连接后重新导出。'**
  String get wifiErrorTimeout;

  /// No description provided for @wifiErrorWebSocket.
  ///
  /// In zh, this message translates to:
  /// **'无法连接设备热点，导出没有开始。请确认已加入设备热点后重新导出。'**
  String get wifiErrorWebSocket;

  /// No description provided for @wifiErrorRejected.
  ///
  /// In zh, this message translates to:
  /// **'设备拒绝了 Wi-Fi 配置，请重新开始导出。'**
  String get wifiErrorRejected;

  /// No description provided for @wifiErrorSelfHealAction.
  ///
  /// In zh, this message translates to:
  /// **'请保持设备靠近电脑后重新导出。'**
  String get wifiErrorSelfHealAction;

  /// No description provided for @wifiErrorExportCancelled.
  ///
  /// In zh, this message translates to:
  /// **'已取消 Wi-Fi 导出'**
  String get wifiErrorExportCancelled;

  /// No description provided for @wifiErrorNoConfig.
  ///
  /// In zh, this message translates to:
  /// **'设备未返回 Wi‑Fi 配置'**
  String get wifiErrorNoConfig;

  /// No description provided for @wifiErrorPublishFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法保存录音文件，原有文件未受影响。请重试。'**
  String get wifiErrorPublishFailed;

  /// No description provided for @wifiProgressOpeningSoftAp.
  ///
  /// In zh, this message translates to:
  /// **'正在开启设备 SoftAP…'**
  String get wifiProgressOpeningSoftAp;

  /// No description provided for @wifiProgressStartingHotspot.
  ///
  /// In zh, this message translates to:
  /// **'设备热点启动中…'**
  String get wifiProgressStartingHotspot;

  /// No description provided for @wifiProgressJoinHotspot.
  ///
  /// In zh, this message translates to:
  /// **'设备热点已就绪，请加入「{ssid}」'**
  String wifiProgressJoinHotspot(String ssid);

  /// No description provided for @wifiProgressHotspotTimeout.
  ///
  /// In zh, this message translates to:
  /// **'设备热点超时'**
  String get wifiProgressHotspotTimeout;

  /// No description provided for @wifiProgressConnectingWs.
  ///
  /// In zh, this message translates to:
  /// **'正在连接 WebSocket {endpoint}…'**
  String wifiProgressConnectingWs(String endpoint);

  /// No description provided for @wifiProgressConnectingWsAttempt.
  ///
  /// In zh, this message translates to:
  /// **'正在连接 WebSocket {endpoint}…（{attempt}/3）'**
  String wifiProgressConnectingWsAttempt(String endpoint, int attempt);

  /// No description provided for @wifiProgressNoFilesSaved.
  ///
  /// In zh, this message translates to:
  /// **'未保存任何文件'**
  String get wifiProgressNoFilesSaved;

  /// No description provided for @wifiProgressExportedCount.
  ///
  /// In zh, this message translates to:
  /// **'已导出 {count} 个文件'**
  String wifiProgressExportedCount(int count);

  /// No description provided for @wifiProgressSavedFile.
  ///
  /// In zh, this message translates to:
  /// **'已保存 {name}'**
  String wifiProgressSavedFile(String name);

  /// No description provided for @wifiProgressTransferring.
  ///
  /// In zh, this message translates to:
  /// **'正在传输 {title}…'**
  String wifiProgressTransferring(String title);

  /// No description provided for @wifiProgressAutoJoining.
  ///
  /// In zh, this message translates to:
  /// **'正在自动连接设备热点「{ssid}」…'**
  String wifiProgressAutoJoining(String ssid);

  /// No description provided for @wifiProgressAutoJoinFailed.
  ///
  /// In zh, this message translates to:
  /// **'未能自动连接设备热点，请手动加入「{ssid}」'**
  String wifiProgressAutoJoinFailed(String ssid);

  /// No description provided for @wifiProgressAutoJoined.
  ///
  /// In zh, this message translates to:
  /// **'已连接设备热点「{ssid}」'**
  String wifiProgressAutoJoined(String ssid);

  /// No description provided for @wifiSheetJoiningHotspot.
  ///
  /// In zh, this message translates to:
  /// **'正在连接设备热点…'**
  String get wifiSheetJoiningHotspot;

  /// No description provided for @wifiSheetOneClickNotice.
  ///
  /// In zh, this message translates to:
  /// **'导出期间这台 Mac 会临时连接设备热点，期间无法上网；结束后会自动断开并恢复原来的网络。'**
  String get wifiSheetOneClickNotice;

  /// No description provided for @wifiSheetSwitchToManual.
  ///
  /// In zh, this message translates to:
  /// **'改为手动加入'**
  String get wifiSheetSwitchToManual;

  /// No description provided for @wifiSheetLeavingHotspot.
  ///
  /// In zh, this message translates to:
  /// **'导出完成，正在断开设备热点并恢复网络…'**
  String get wifiSheetLeavingHotspot;

  /// No description provided for @wifiSheetNetworkRestored.
  ///
  /// In zh, this message translates to:
  /// **'已恢复原来的网络'**
  String get wifiSheetNetworkRestored;

  /// No description provided for @wifiSheetNetworkLeftHotspot.
  ///
  /// In zh, this message translates to:
  /// **'已断开设备热点'**
  String get wifiSheetNetworkLeftHotspot;

  /// No description provided for @wifiSheetNetworkAttention.
  ///
  /// In zh, this message translates to:
  /// **'这台 Mac 仍连接着设备热点'**
  String get wifiSheetNetworkAttention;

  /// No description provided for @wifiSheetNetworkAttentionRestore.
  ///
  /// In zh, this message translates to:
  /// **'已断开设备热点，但未能确认原网络已恢复'**
  String get wifiSheetNetworkAttentionRestore;

  /// No description provided for @wifiStartupRecoveryRestoredNotice.
  ///
  /// In zh, this message translates to:
  /// **'检测到上次 Wi‑Fi 导出意外中断，已自动断开设备热点并恢复原网络。'**
  String get wifiStartupRecoveryRestoredNotice;

  /// No description provided for @wifiStartupRecoveryLeftNotice.
  ///
  /// In zh, this message translates to:
  /// **'检测到上次 Wi‑Fi 导出意外中断，已自动断开设备热点。'**
  String get wifiStartupRecoveryLeftNotice;

  /// No description provided for @wifiSheetRetryLeave.
  ///
  /// In zh, this message translates to:
  /// **'再试一次'**
  String get wifiSheetRetryLeave;

  /// No description provided for @wifiSheetRetryAutoJoin.
  ///
  /// In zh, this message translates to:
  /// **'重试自动连接'**
  String get wifiSheetRetryAutoJoin;

  /// No description provided for @wifiProgressAutoJoinAdminRequired.
  ///
  /// In zh, this message translates to:
  /// **'系统要求管理员授权，无法自动加入设备热点，请手动加入并打开 Wi‑Fi 设置。'**
  String get wifiProgressAutoJoinAdminRequired;

  /// No description provided for @wifiProgressAutoJoinWifiOff.
  ///
  /// In zh, this message translates to:
  /// **'Wi‑Fi 未打开，请先打开 Wi‑Fi 再手动加入设备热点。'**
  String get wifiProgressAutoJoinWifiOff;

  /// No description provided for @wifiErrorDecryptUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'无法解密文件 {fileId} 的数据（文件密钥不可用），已放弃本次导出。'**
  String wifiErrorDecryptUnavailable(int fileId);

  /// No description provided for @wifiErrorNoFileHead.
  ///
  /// In zh, this message translates to:
  /// **'未收到文件头，无法确认加密状态，已放弃本次导出。'**
  String get wifiErrorNoFileHead;

  /// No description provided for @wifiErrorSliceDecryptFailed.
  ///
  /// In zh, this message translates to:
  /// **'文件 {fileId} 的切片解密失败，已放弃本次导出。'**
  String wifiErrorSliceDecryptFailed(String fileId);

  /// No description provided for @wifiErrorDataNotDecrypted.
  ///
  /// In zh, this message translates to:
  /// **'文件数据未解密（缺少可用的文件密钥），已放弃本次导出。'**
  String get wifiErrorDataNotDecrypted;

  /// No description provided for @wifiErrorSliceOutOfRange.
  ///
  /// In zh, this message translates to:
  /// **'切片 {seq} 超出文件长度（{expectedFrames} 帧），已放弃本次导出。'**
  String wifiErrorSliceOutOfRange(int seq, int expectedFrames);

  /// No description provided for @wifiErrorSliceConflict.
  ///
  /// In zh, this message translates to:
  /// **'切片 {seq} 与已接收的内容不一致，已放弃本次导出。'**
  String wifiErrorSliceConflict(int seq);

  /// No description provided for @wifiErrorSliceSequence.
  ///
  /// In zh, this message translates to:
  /// **'切片序号不连续（期望 {expected}，收到 {seq}），已放弃本次导出。'**
  String wifiErrorSliceSequence(int expected, int seq);

  /// No description provided for @wifiErrorFileNotFound.
  ///
  /// In zh, this message translates to:
  /// **'设备上找不到文件 {fileId}'**
  String wifiErrorFileNotFound(int fileId);

  /// No description provided for @wifiErrorNoFileData.
  ///
  /// In zh, this message translates to:
  /// **'未收到文件 {fileId} 的数据。请确认已加入 SoftAP {ssid}。'**
  String wifiErrorNoFileData(int fileId, String ssid);

  /// No description provided for @wifiErrorUnknownLength.
  ///
  /// In zh, this message translates to:
  /// **'无法确认文件 {fileId} 的长度（清单与文件头都未给出大小），已放弃本次导出。'**
  String wifiErrorUnknownLength(int fileId);

  /// No description provided for @wifiErrorIncompleteFile.
  ///
  /// In zh, this message translates to:
  /// **'未接收完整文件 {fileId}（{received}/{expected} 字节，{frames}/{expectedFrames} 帧），已放弃本次导出。'**
  String wifiErrorIncompleteFile(
    int fileId,
    int received,
    int expected,
    int frames,
    int expectedFrames,
  );

  /// No description provided for @wifiErrorIncompleteFileBytes.
  ///
  /// In zh, this message translates to:
  /// **'未接收完整文件 {fileId}（{received}/{expected} 字节），已放弃本次导出。'**
  String wifiErrorIncompleteFileBytes(int fileId, int received, int expected);

  /// No description provided for @profileFarDescription.
  ///
  /// In zh, this message translates to:
  /// **'设备放在桌面或房间另一侧；强 AGC、噪声门、轻微存在感提升'**
  String get profileFarDescription;

  /// No description provided for @profileShirtDescription.
  ///
  /// In zh, this message translates to:
  /// **'夹在衣领/胸前，距嘴约 15–30 cm；去衣物低频、中度 AGC'**
  String get profileShirtDescription;

  /// No description provided for @profileCloseDescription.
  ///
  /// In zh, this message translates to:
  /// **'麦克风正对嘴，距离 10 cm 以内；衰减为主、防爆音限幅'**
  String get profileCloseDescription;

  /// No description provided for @profileOffDescription.
  ///
  /// In zh, this message translates to:
  /// **'关闭软件声场处理，直接输出原始解码音频'**
  String get profileOffDescription;

  /// No description provided for @audioErrorFileMissing.
  ///
  /// In zh, this message translates to:
  /// **'文件不存在：{path}'**
  String audioErrorFileMissing(String path);

  /// No description provided for @audioErrorEmptyFile.
  ///
  /// In zh, this message translates to:
  /// **'文件为空'**
  String get audioErrorEmptyFile;

  /// No description provided for @audioErrorPlayableInvalid.
  ///
  /// In zh, this message translates to:
  /// **'生成的可播放文件无效'**
  String get audioErrorPlayableInvalid;

  /// No description provided for @audioErrorSourceChanged.
  ///
  /// In zh, this message translates to:
  /// **'源文件已改变，请重试'**
  String get audioErrorSourceChanged;

  /// No description provided for @audioErrorNoAudioData.
  ///
  /// In zh, this message translates to:
  /// **'无音频数据'**
  String get audioErrorNoAudioData;

  /// No description provided for @audioErrorRawEncrypted.
  ///
  /// In zh, this message translates to:
  /// **'加密的原始文件无法转换'**
  String get audioErrorRawEncrypted;

  /// No description provided for @firmwarePassiveBindingKey.
  ///
  /// In zh, this message translates to:
  /// **'当前固件 {version} 可能需要绑定密钥认证（0B/8B），本版本未实现；绑定、解绑与设备端录音列表可能被设备拒绝。'**
  String firmwarePassiveBindingKey(String version);

  /// No description provided for @firmwarePassiveNewer.
  ///
  /// In zh, this message translates to:
  /// **'当前固件 {version} 高于本版本验证过的 {baseline}，兼容性未验证；若连接或录音列表失败，可能与固件版本有关。'**
  String firmwarePassiveNewer(String version, String baseline);

  /// No description provided for @firmwareShortBindingKey.
  ///
  /// In zh, this message translates to:
  /// **'固件 {version} 可能需绑定密钥认证'**
  String firmwareShortBindingKey(String version);

  /// No description provided for @firmwareShortNewer.
  ///
  /// In zh, this message translates to:
  /// **'固件 {version} 高于已验证版本'**
  String firmwareShortNewer(String version);

  /// No description provided for @firmwareClauseBindingKey.
  ///
  /// In zh, this message translates to:
  /// **'；固件 {version} 可能需绑定密钥认证'**
  String firmwareClauseBindingKey(String version);

  /// No description provided for @firmwareClauseNewer.
  ///
  /// In zh, this message translates to:
  /// **'；固件 {version} 高于已验证版本'**
  String firmwareClauseNewer(String version);

  /// No description provided for @firmwareClauseUnknown.
  ///
  /// In zh, this message translates to:
  /// **'；设备固件版本未能识别'**
  String get firmwareClauseUnknown;

  /// No description provided for @protocolFileLabel.
  ///
  /// In zh, this message translates to:
  /// **'文件 {fileId}'**
  String protocolFileLabel(int fileId);

  /// No description provided for @exportLabelEmpty.
  ///
  /// In zh, this message translates to:
  /// **'请输入文件名'**
  String get exportLabelEmpty;

  /// No description provided for @exportLabelTooLong.
  ///
  /// In zh, this message translates to:
  /// **'文件名不能超过 100 个字符'**
  String get exportLabelTooLong;

  /// No description provided for @exportLabelInvalidChars.
  ///
  /// In zh, this message translates to:
  /// **'文件名不能包含 \\ / : * ? \" < > |'**
  String get exportLabelInvalidChars;

  /// No description provided for @exportUnsupportedFormat.
  ///
  /// In zh, this message translates to:
  /// **'不支持此文件格式'**
  String get exportUnsupportedFormat;

  /// No description provided for @settingsAsrAddProfile.
  ///
  /// In zh, this message translates to:
  /// **'添加服务'**
  String get settingsAsrAddProfile;

  /// No description provided for @settingsAsrProfileLabel.
  ///
  /// In zh, this message translates to:
  /// **'名称'**
  String get settingsAsrProfileLabel;

  /// No description provided for @settingsAsrProfileLabelHint.
  ///
  /// In zh, this message translates to:
  /// **'例如：我的转写服务'**
  String get settingsAsrProfileLabelHint;

  /// No description provided for @settingsAsrProviderLabel.
  ///
  /// In zh, this message translates to:
  /// **'服务商'**
  String get settingsAsrProviderLabel;

  /// No description provided for @settingsAsrProviderOpenAi.
  ///
  /// In zh, this message translates to:
  /// **'OpenAI 兼容'**
  String get settingsAsrProviderOpenAi;

  /// No description provided for @settingsAsrProviderInference.
  ///
  /// In zh, this message translates to:
  /// **'原生 /inference'**
  String get settingsAsrProviderInference;

  /// No description provided for @settingsAsrProviderDoubao.
  ///
  /// In zh, this message translates to:
  /// **'火山引擎豆包'**
  String get settingsAsrProviderDoubao;

  /// No description provided for @settingsAsrProviderXfyunIat.
  ///
  /// In zh, this message translates to:
  /// **'科大讯飞·语音听写'**
  String get settingsAsrProviderXfyunIat;

  /// No description provided for @settingsAsrProviderXfyunLfasr.
  ///
  /// In zh, this message translates to:
  /// **'科大讯飞·录音文件转写'**
  String get settingsAsrProviderXfyunLfasr;

  /// No description provided for @settingsAsrProviderSiliconflow.
  ///
  /// In zh, this message translates to:
  /// **'硅基流动'**
  String get settingsAsrProviderSiliconflow;

  /// No description provided for @settingsAsrProviderTogether.
  ///
  /// In zh, this message translates to:
  /// **'Together'**
  String get settingsAsrProviderTogether;

  /// No description provided for @settingsAsrProviderMistral.
  ///
  /// In zh, this message translates to:
  /// **'Mistral'**
  String get settingsAsrProviderMistral;

  /// No description provided for @settingsAsrProviderGroq.
  ///
  /// In zh, this message translates to:
  /// **'Groq'**
  String get settingsAsrProviderGroq;

  /// No description provided for @settingsAsrProviderCustom.
  ///
  /// In zh, this message translates to:
  /// **'自定义'**
  String get settingsAsrProviderCustom;

  /// No description provided for @settingsAsrProviderXfyunRtasr.
  ///
  /// In zh, this message translates to:
  /// **'科大讯飞·实时语音转写'**
  String get settingsAsrProviderXfyunRtasr;

  /// No description provided for @settingsAsrProfileEditTooltip.
  ///
  /// In zh, this message translates to:
  /// **'编辑'**
  String get settingsAsrProfileEditTooltip;

  /// No description provided for @settingsAsrProfileDeleteTooltip.
  ///
  /// In zh, this message translates to:
  /// **'删除'**
  String get settingsAsrProfileDeleteTooltip;

  /// No description provided for @settingsAsrProfileTestTooltip.
  ///
  /// In zh, this message translates to:
  /// **'发送测试音频'**
  String get settingsAsrProfileTestTooltip;

  /// No description provided for @settingsAsrSecretKey.
  ///
  /// In zh, this message translates to:
  /// **'API Key'**
  String get settingsAsrSecretKey;

  /// No description provided for @settingsAsrSecretAppId.
  ///
  /// In zh, this message translates to:
  /// **'App ID'**
  String get settingsAsrSecretAppId;

  /// No description provided for @settingsAsrSecretApiSecret.
  ///
  /// In zh, this message translates to:
  /// **'APISecret'**
  String get settingsAsrSecretApiSecret;

  /// No description provided for @settingsAsrSecretAccessToken.
  ///
  /// In zh, this message translates to:
  /// **'Access Token'**
  String get settingsAsrSecretAccessToken;

  /// No description provided for @settingsAsrSecretHint.
  ///
  /// In zh, this message translates to:
  /// **'留空保持不变'**
  String get settingsAsrSecretHint;

  /// No description provided for @settingsAsrSecretHintNew.
  ///
  /// In zh, this message translates to:
  /// **'请输入凭据'**
  String get settingsAsrSecretHintNew;

  /// No description provided for @settingsAsrSecretStored.
  ///
  /// In zh, this message translates to:
  /// **'已保存（留空保持不变）'**
  String get settingsAsrSecretStored;

  /// No description provided for @settingsAsrOptionResourceId.
  ///
  /// In zh, this message translates to:
  /// **'资源 ID'**
  String get settingsAsrOptionResourceId;

  /// No description provided for @settingsAsrOptionAuthMode.
  ///
  /// In zh, this message translates to:
  /// **'鉴权方式'**
  String get settingsAsrOptionAuthMode;

  /// No description provided for @settingsAsrOptionAuthModeAppKey.
  ///
  /// In zh, this message translates to:
  /// **'App ID + Access Token'**
  String get settingsAsrOptionAuthModeAppKey;

  /// No description provided for @settingsAsrOptionAuthModeSingle.
  ///
  /// In zh, this message translates to:
  /// **'单 Key 鉴权'**
  String get settingsAsrOptionAuthModeSingle;

  /// No description provided for @settingsAsrOptionFileMode.
  ///
  /// In zh, this message translates to:
  /// **'文件转写模式'**
  String get settingsAsrOptionFileMode;

  /// No description provided for @settingsAsrOptionFileModeAuto.
  ///
  /// In zh, this message translates to:
  /// **'自动（55 秒内用听写）'**
  String get settingsAsrOptionFileModeAuto;

  /// No description provided for @settingsAsrOptionFileModeIat.
  ///
  /// In zh, this message translates to:
  /// **'语音听写'**
  String get settingsAsrOptionFileModeIat;

  /// No description provided for @settingsAsrOptionFileModeLfasr.
  ///
  /// In zh, this message translates to:
  /// **'录音文件转写'**
  String get settingsAsrOptionFileModeLfasr;

  /// No description provided for @settingsAsrOptionFieldProfile.
  ///
  /// In zh, this message translates to:
  /// **'兼容字段档'**
  String get settingsAsrOptionFieldProfile;

  /// No description provided for @settingsAsrOptionFieldProfileOpenAi.
  ///
  /// In zh, this message translates to:
  /// **'OpenAI 标准'**
  String get settingsAsrOptionFieldProfileOpenAi;

  /// No description provided for @settingsAsrOptionFieldProfileMinimal.
  ///
  /// In zh, this message translates to:
  /// **'精简'**
  String get settingsAsrOptionFieldProfileMinimal;

  /// No description provided for @settingsAsrOptionFieldProfileTogether.
  ///
  /// In zh, this message translates to:
  /// **'Together'**
  String get settingsAsrOptionFieldProfileTogether;

  /// No description provided for @settingsAsrOptionFieldProfileMistral.
  ///
  /// In zh, this message translates to:
  /// **'Mistral'**
  String get settingsAsrOptionFieldProfileMistral;

  /// No description provided for @settingsAsrStatusUnverified.
  ///
  /// In zh, this message translates to:
  /// **'未验证'**
  String get settingsAsrStatusUnverified;

  /// No description provided for @settingsAsrStatusCredentialMissing.
  ///
  /// In zh, this message translates to:
  /// **'凭据缺失'**
  String get settingsAsrStatusCredentialMissing;

  /// No description provided for @settingsAsrStatusVerified.
  ///
  /// In zh, this message translates to:
  /// **'已验证'**
  String get settingsAsrStatusVerified;

  /// No description provided for @settingsAsrStatusNotDownloaded.
  ///
  /// In zh, this message translates to:
  /// **'未下载模型'**
  String get settingsAsrStatusNotDownloaded;

  /// No description provided for @settingsAsrDeleteTitle.
  ///
  /// In zh, this message translates to:
  /// **'删除这个服务？'**
  String get settingsAsrDeleteTitle;

  /// No description provided for @settingsAsrDeleteBody.
  ///
  /// In zh, this message translates to:
  /// **'将删除配置「{name}」及其保存的凭据；从旧版本迁移的遗留密钥条目会保留；历史录音与转写不受影响。'**
  String settingsAsrDeleteBody(String name);

  /// No description provided for @settingsAsrDeleteConfirmAction.
  ///
  /// In zh, this message translates to:
  /// **'删除'**
  String get settingsAsrDeleteConfirmAction;

  /// No description provided for @settingsAsrNoProfiles.
  ///
  /// In zh, this message translates to:
  /// **'还没有保存的云端或自定义服务'**
  String get settingsAsrNoProfiles;

  /// No description provided for @settingsAsrPrivacyPolicyLink.
  ///
  /// In zh, this message translates to:
  /// **'隐私政策'**
  String get settingsAsrPrivacyPolicyLink;

  /// No description provided for @settingsAsrLocalPrivacyNote.
  ///
  /// In zh, this message translates to:
  /// **'本地转写不上传音频；模型下载前会展示来源、许可、体积与校验和。'**
  String get settingsAsrLocalPrivacyNote;

  /// No description provided for @settingsAsrLocalProfileLabel.
  ///
  /// In zh, this message translates to:
  /// **'内置本地引擎'**
  String get settingsAsrLocalProfileLabel;

  /// No description provided for @settingsAsrLocalEngineStatus.
  ///
  /// In zh, this message translates to:
  /// **'引擎状态：{state}'**
  String settingsAsrLocalEngineStatus(String state);

  /// No description provided for @settingsAsrLocalEngineStateStopped.
  ///
  /// In zh, this message translates to:
  /// **'未运行'**
  String get settingsAsrLocalEngineStateStopped;

  /// No description provided for @settingsAsrLocalEngineStateStarting.
  ///
  /// In zh, this message translates to:
  /// **'启动中'**
  String get settingsAsrLocalEngineStateStarting;

  /// No description provided for @settingsAsrLocalEngineStateReady.
  ///
  /// In zh, this message translates to:
  /// **'就绪'**
  String get settingsAsrLocalEngineStateReady;

  /// No description provided for @settingsAsrLocalEngineStateFailed.
  ///
  /// In zh, this message translates to:
  /// **'失败'**
  String get settingsAsrLocalEngineStateFailed;

  /// No description provided for @settingsAsrLocalReleaseNow.
  ///
  /// In zh, this message translates to:
  /// **'释放内存'**
  String get settingsAsrLocalReleaseNow;

  /// No description provided for @settingsAsrLocalReleaseDone.
  ///
  /// In zh, this message translates to:
  /// **'已释放本地引擎占用的内存'**
  String get settingsAsrLocalReleaseDone;

  /// No description provided for @settingsAsrLocalRecommendedBadge.
  ///
  /// In zh, this message translates to:
  /// **'推荐'**
  String get settingsAsrLocalRecommendedBadge;

  /// No description provided for @settingsAsrLocalCurrentBadge.
  ///
  /// In zh, this message translates to:
  /// **'当前模型'**
  String get settingsAsrLocalCurrentBadge;

  /// No description provided for @settingsAsrLocalTierDefault.
  ///
  /// In zh, this message translates to:
  /// **'默认（中文 / 中英）'**
  String get settingsAsrLocalTierDefault;

  /// No description provided for @settingsAsrLocalTierFlagship.
  ///
  /// In zh, this message translates to:
  /// **'旗舰（中文 / 中英）'**
  String get settingsAsrLocalTierFlagship;

  /// No description provided for @settingsAsrLocalTierMultilingual.
  ///
  /// In zh, this message translates to:
  /// **'多语言'**
  String get settingsAsrLocalTierMultilingual;

  /// No description provided for @settingsAsrLocalModelUpgraded.
  ///
  /// In zh, this message translates to:
  /// **'当前本地模型不再支持，请改选 Qwen3-ASR-0.6B 或下载受支持模型'**
  String get settingsAsrLocalModelUpgraded;

  /// No description provided for @settingsAsrLocalFilesLine.
  ///
  /// In zh, this message translates to:
  /// **'共 {count} 个文件'**
  String settingsAsrLocalFilesLine(int count);

  /// No description provided for @settingsAsrLocalQuantSizeLine.
  ///
  /// In zh, this message translates to:
  /// **'{quant} · {size}'**
  String settingsAsrLocalQuantSizeLine(String quant, String size);

  /// No description provided for @settingsAsrLocalLicenseLine.
  ///
  /// In zh, this message translates to:
  /// **'许可：{license}'**
  String settingsAsrLocalLicenseLine(String license);

  /// No description provided for @settingsAsrLocalMemoryLine.
  ///
  /// In zh, this message translates to:
  /// **'内存约 {mb} MiB'**
  String settingsAsrLocalMemoryLine(int mb);

  /// No description provided for @settingsAsrLocalChecksumLine.
  ///
  /// In zh, this message translates to:
  /// **'SHA-256 校验和 {prefix}'**
  String settingsAsrLocalChecksumLine(String prefix);

  /// No description provided for @settingsAsrLocalSourceLine.
  ///
  /// In zh, this message translates to:
  /// **'来源：{source}'**
  String settingsAsrLocalSourceLine(String source);

  /// No description provided for @settingsAsrLocalMirrorLine.
  ///
  /// In zh, this message translates to:
  /// **'自定义镜像：{url}'**
  String settingsAsrLocalMirrorLine(String url);

  /// No description provided for @settingsAsrLocalStatusDownloading.
  ///
  /// In zh, this message translates to:
  /// **'下载中 {percent}%'**
  String settingsAsrLocalStatusDownloading(int percent);

  /// No description provided for @settingsAsrLocalStatusVerifying.
  ///
  /// In zh, this message translates to:
  /// **'校验中'**
  String get settingsAsrLocalStatusVerifying;

  /// No description provided for @settingsAsrLocalStatusReady.
  ///
  /// In zh, this message translates to:
  /// **'已就绪'**
  String get settingsAsrLocalStatusReady;

  /// No description provided for @settingsAsrLocalStatusFailed.
  ///
  /// In zh, this message translates to:
  /// **'下载失败'**
  String get settingsAsrLocalStatusFailed;

  /// No description provided for @settingsAsrLocalActionDownload.
  ///
  /// In zh, this message translates to:
  /// **'下载'**
  String get settingsAsrLocalActionDownload;

  /// No description provided for @settingsAsrLocalActionResume.
  ///
  /// In zh, this message translates to:
  /// **'续传'**
  String get settingsAsrLocalActionResume;

  /// No description provided for @settingsAsrLocalActionDelete.
  ///
  /// In zh, this message translates to:
  /// **'删除'**
  String get settingsAsrLocalActionDelete;

  /// No description provided for @settingsAsrLocalActionSetActive.
  ///
  /// In zh, this message translates to:
  /// **'设为当前'**
  String get settingsAsrLocalActionSetActive;

  /// No description provided for @settingsAsrLocalErrorInvalidModel.
  ///
  /// In zh, this message translates to:
  /// **'模型信息无效，请重新选择模型'**
  String get settingsAsrLocalErrorInvalidModel;

  /// No description provided for @settingsAsrLocalErrorInvalidSource.
  ///
  /// In zh, this message translates to:
  /// **'下载源无效'**
  String get settingsAsrLocalErrorInvalidSource;

  /// No description provided for @settingsAsrLocalErrorInvalidMirrorUrl.
  ///
  /// In zh, this message translates to:
  /// **'镜像地址无效，请输入完整的 http 或 https 地址'**
  String get settingsAsrLocalErrorInvalidMirrorUrl;

  /// No description provided for @settingsAsrLocalErrorNoSource.
  ///
  /// In zh, this message translates to:
  /// **'没有可用的下载源'**
  String get settingsAsrLocalErrorNoSource;

  /// No description provided for @settingsAsrLocalErrorDiskCheckFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法检查磁盘可用空间'**
  String get settingsAsrLocalErrorDiskCheckFailed;

  /// No description provided for @settingsAsrLocalErrorInsufficientDiskSpace.
  ///
  /// In zh, this message translates to:
  /// **'磁盘空间不足，至少需要模型体积的 1.2 倍'**
  String get settingsAsrLocalErrorInsufficientDiskSpace;

  /// No description provided for @settingsAsrLocalErrorNetwork.
  ///
  /// In zh, this message translates to:
  /// **'网络请求失败，请检查网络或代理设置'**
  String get settingsAsrLocalErrorNetwork;

  /// No description provided for @settingsAsrLocalErrorIo.
  ///
  /// In zh, this message translates to:
  /// **'读写模型文件失败，请重试'**
  String get settingsAsrLocalErrorIo;

  /// No description provided for @settingsAsrLocalErrorHttpStatus.
  ///
  /// In zh, this message translates to:
  /// **'下载失败（HTTP {code}）'**
  String settingsAsrLocalErrorHttpStatus(int code);

  /// No description provided for @settingsAsrLocalErrorContentLength.
  ///
  /// In zh, this message translates to:
  /// **'服务器返回的文件大小与目录不一致'**
  String get settingsAsrLocalErrorContentLength;

  /// No description provided for @settingsAsrLocalErrorSizeMismatch.
  ///
  /// In zh, this message translates to:
  /// **'下载的文件大小与目录不一致'**
  String get settingsAsrLocalErrorSizeMismatch;

  /// No description provided for @settingsAsrLocalErrorChecksum.
  ///
  /// In zh, this message translates to:
  /// **'文件校验和不匹配，请重新下载'**
  String get settingsAsrLocalErrorChecksum;

  /// No description provided for @settingsAsrLocalErrorInvalidFile.
  ///
  /// In zh, this message translates to:
  /// **'下载的文件格式无效'**
  String get settingsAsrLocalErrorInvalidFile;

  /// No description provided for @settingsAsrLocalErrorManifest.
  ///
  /// In zh, this message translates to:
  /// **'写入模型清单失败'**
  String get settingsAsrLocalErrorManifest;

  /// No description provided for @settingsAsrLocalErrorProxy.
  ///
  /// In zh, this message translates to:
  /// **'系统代理配置不受支持（例如 PAC 脚本或 SOCKS），无法自动重试；请改用自定义镜像'**
  String get settingsAsrLocalErrorProxy;

  /// No description provided for @settingsAsrLocalErrorDelete.
  ///
  /// In zh, this message translates to:
  /// **'删除模型失败，请重试'**
  String get settingsAsrLocalErrorDelete;

  /// No description provided for @settingsAsrLocalErrorGeneric.
  ///
  /// In zh, this message translates to:
  /// **'下载失败，请重试'**
  String get settingsAsrLocalErrorGeneric;

  /// No description provided for @settingsAsrLocalPartialFailedSegment.
  ///
  /// In zh, this message translates to:
  /// **'[转写失败]'**
  String get settingsAsrLocalPartialFailedSegment;

  /// No description provided for @settingsAsrLocalPartialNotice.
  ///
  /// In zh, this message translates to:
  /// **'部分片段转写失败，结果不完整'**
  String get settingsAsrLocalPartialNotice;

  /// No description provided for @settingsAsrLocalMirrorLabel.
  ///
  /// In zh, this message translates to:
  /// **'自定义镜像 URL'**
  String get settingsAsrLocalMirrorLabel;

  /// No description provided for @settingsAsrLocalMirrorHint.
  ///
  /// In zh, this message translates to:
  /// **'https://example.com/file'**
  String get settingsAsrLocalMirrorHint;

  /// No description provided for @settingsAsrLocalMirrorHelp.
  ///
  /// In zh, this message translates to:
  /// **'可选：留空则使用官方下载源；自定义镜像仍按固定校验和校验'**
  String get settingsAsrLocalMirrorHelp;

  /// No description provided for @settingsAsrLocalIdleLabel.
  ///
  /// In zh, this message translates to:
  /// **'空闲释放（秒）'**
  String get settingsAsrLocalIdleLabel;

  /// No description provided for @settingsAsrLocalIdleRangeError.
  ///
  /// In zh, this message translates to:
  /// **'空闲时长需为 {minSeconds}–{maxSeconds} 秒的整数（默认 {defaultSeconds}）'**
  String settingsAsrLocalIdleRangeError(
    int minSeconds,
    int maxSeconds,
    int defaultSeconds,
  );

  /// No description provided for @settingsAsrLocalContextLabel.
  ///
  /// In zh, this message translates to:
  /// **'热词 / 上下文（可选）'**
  String get settingsAsrLocalContextLabel;

  /// No description provided for @settingsAsrLocalContextHint.
  ///
  /// In zh, this message translates to:
  /// **'例如：专有名词、人名或领域词'**
  String get settingsAsrLocalContextHint;

  /// No description provided for @settingsAsrLocalContextHelp.
  ///
  /// In zh, this message translates to:
  /// **'仅 Qwen3-ASR 模型使用热词与上下文，其他模型会忽略。'**
  String get settingsAsrLocalContextHelp;

  /// No description provided for @settingsAsrLocalSaveSettings.
  ///
  /// In zh, this message translates to:
  /// **'保存引擎设置'**
  String get settingsAsrLocalSaveSettings;

  /// No description provided for @settingsAsrLocalSettingsSaved.
  ///
  /// In zh, this message translates to:
  /// **'本地引擎设置已保存'**
  String get settingsAsrLocalSettingsSaved;

  /// No description provided for @settingsAsrLocalModelSelected.
  ///
  /// In zh, this message translates to:
  /// **'已切换到本地模型：{name}'**
  String settingsAsrLocalModelSelected(String name);

  /// No description provided for @settingsAsrLocalDeleteTitle.
  ///
  /// In zh, this message translates to:
  /// **'删除这个模型？'**
  String get settingsAsrLocalDeleteTitle;

  /// No description provided for @settingsAsrLocalDeleteBody.
  ///
  /// In zh, this message translates to:
  /// **'将删除 {name}（{size}）并释放磁盘空间；之后需要时要重新下载。'**
  String settingsAsrLocalDeleteBody(String name, String size);

  /// No description provided for @settingsAsrLocalDeleteInUseWarning.
  ///
  /// In zh, this message translates to:
  /// **'本地引擎正在使用 {name}；删除后需切换模型才能再次转写。'**
  String settingsAsrLocalDeleteInUseWarning(String name);

  /// No description provided for @settingsAsrLocalDeleted.
  ///
  /// In zh, this message translates to:
  /// **'已删除模型 {name}'**
  String settingsAsrLocalDeleted(String name);

  /// No description provided for @settingsAsrErrorAuth.
  ///
  /// In zh, this message translates to:
  /// **'鉴权失败，请检查凭据是否正确'**
  String get settingsAsrErrorAuth;

  /// No description provided for @settingsAsrErrorNotEnabled.
  ///
  /// In zh, this message translates to:
  /// **'该应用未开通此服务，请在服务商控制台开通后重试'**
  String get settingsAsrErrorNotEnabled;

  /// No description provided for @settingsAsrErrorQuota.
  ///
  /// In zh, this message translates to:
  /// **'配额不足或请求被限流，请稍后重试'**
  String get settingsAsrErrorQuota;

  /// No description provided for @settingsAsrErrorInvalidRequest.
  ///
  /// In zh, this message translates to:
  /// **'请求参数不被接受，请检查配置后重试'**
  String get settingsAsrErrorInvalidRequest;

  /// No description provided for @settingsAsrErrorNetwork.
  ///
  /// In zh, this message translates to:
  /// **'无法连接服务，请检查网络或端点地址'**
  String get settingsAsrErrorNetwork;

  /// No description provided for @settingsAsrErrorTimeout.
  ///
  /// In zh, this message translates to:
  /// **'请求超时，请稍后重试'**
  String get settingsAsrErrorTimeout;

  /// No description provided for @settingsAsrErrorServer.
  ///
  /// In zh, this message translates to:
  /// **'服务商内部错误，请稍后重试'**
  String get settingsAsrErrorServer;

  /// No description provided for @settingsAsrErrorEmptyAudio.
  ///
  /// In zh, this message translates to:
  /// **'音频为空或没有可识别的语音'**
  String get settingsAsrErrorEmptyAudio;

  /// No description provided for @settingsAsrErrorUnknown.
  ///
  /// In zh, this message translates to:
  /// **'转写服务返回了未知错误'**
  String get settingsAsrErrorUnknown;

  /// No description provided for @settingsAsrErrorClockSkew.
  ///
  /// In zh, this message translates to:
  /// **'系统时间与服务商偏差超过 5 分钟，请校准系统时间'**
  String get settingsAsrErrorClockSkew;

  /// No description provided for @settingsAsrErrorInvalidAudio.
  ///
  /// In zh, this message translates to:
  /// **'音频格式不受支持，请检查采样率与编码'**
  String get settingsAsrErrorInvalidAudio;

  /// No description provided for @settingsAsrErrorKeepAudio.
  ///
  /// In zh, this message translates to:
  /// **'8 秒内没有收到音频，请保持连续送音频'**
  String get settingsAsrErrorKeepAudio;

  /// No description provided for @settingsAsrErrorAudioTooLong.
  ///
  /// In zh, this message translates to:
  /// **'音频时长超过单次限制，请缩短或分段后重试'**
  String get settingsAsrErrorAudioTooLong;

  /// No description provided for @settingsAsrErrorAudioTooShort.
  ///
  /// In zh, this message translates to:
  /// **'音频时长过短，无法识别'**
  String get settingsAsrErrorAudioTooShort;

  /// No description provided for @settingsAsrErrorIdleTimeout.
  ///
  /// In zh, this message translates to:
  /// **'会话空闲超时，请重试'**
  String get settingsAsrErrorIdleTimeout;

  /// No description provided for @settingsAsrErrorChunkTooLarge.
  ///
  /// In zh, this message translates to:
  /// **'音频分块过大，请调小分块后重试'**
  String get settingsAsrErrorChunkTooLarge;

  /// No description provided for @settingsAsrErrorNotConfigured.
  ///
  /// In zh, this message translates to:
  /// **'请先选择或配置转写服务'**
  String get settingsAsrErrorNotConfigured;

  /// No description provided for @settingsAsrErrorLocalModelMissing.
  ///
  /// In zh, this message translates to:
  /// **'请先下载所选本地模型'**
  String get settingsAsrErrorLocalModelMissing;

  /// No description provided for @settingsAsrErrorLocalEngineUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'本地转写引擎不可用，请重试'**
  String get settingsAsrErrorLocalEngineUnavailable;

  /// No description provided for @settingsAsrErrorLocalEngineStartFailed.
  ///
  /// In zh, this message translates to:
  /// **'本地转写引擎启动失败'**
  String get settingsAsrErrorLocalEngineStartFailed;

  /// No description provided for @settingsAsrErrorLocalTranscriptionIncomplete.
  ///
  /// In zh, this message translates to:
  /// **'本地转写不完整，部分音频未转写'**
  String get settingsAsrErrorLocalTranscriptionIncomplete;

  /// No description provided for @settingsAsrFallbackIatNotice.
  ///
  /// In zh, this message translates to:
  /// **'录音文件转写未开通或配额不足，已改用语音听写分段转写'**
  String get settingsAsrFallbackIatNotice;

  /// No description provided for @settingsAsrProfileSaved.
  ///
  /// In zh, this message translates to:
  /// **'已保存服务配置。'**
  String get settingsAsrProfileSaved;

  /// No description provided for @settingsAsrProfileCredentialMissing.
  ///
  /// In zh, this message translates to:
  /// **'请填写必填凭据后再保存'**
  String get settingsAsrProfileCredentialMissing;

  /// No description provided for @settingsAsrProfileInvalidId.
  ///
  /// In zh, this message translates to:
  /// **'配置标识无效'**
  String get settingsAsrProfileInvalidId;

  /// No description provided for @settingsAsrProfileInvalidSecret.
  ///
  /// In zh, this message translates to:
  /// **'凭据格式无效：不能包含空格、换行或非 ASCII 字符'**
  String get settingsAsrProfileInvalidSecret;

  /// No description provided for @settingsAsrProfileNotFound.
  ///
  /// In zh, this message translates to:
  /// **'配置不存在或已被删除'**
  String get settingsAsrProfileNotFound;

  /// No description provided for @settingsAsrProfileDeleteFailed.
  ///
  /// In zh, this message translates to:
  /// **'删除配置失败：{error}'**
  String settingsAsrProfileDeleteFailed(String error);

  /// No description provided for @settingsAsrProfileUnsupportedSchema.
  ///
  /// In zh, this message translates to:
  /// **'配置由更新版本的 App 创建，当前版本不会修改它'**
  String get settingsAsrProfileUnsupportedSchema;

  /// No description provided for @settingsAsrProfileCorrupt.
  ///
  /// In zh, this message translates to:
  /// **'配置文件损坏；首次保存时会先备份原文件'**
  String get settingsAsrProfileCorrupt;

  /// No description provided for @settingsAsrProfileBlocked.
  ///
  /// In zh, this message translates to:
  /// **'上次保存尚未确认，请在下方选择「重试保存」或「放弃未确认更改」'**
  String get settingsAsrProfileBlocked;

  /// No description provided for @settingsAsrProfileSecretSaveFailed.
  ///
  /// In zh, this message translates to:
  /// **'凭据保存失败，请重试'**
  String get settingsAsrProfileSecretSaveFailed;

  /// No description provided for @settingsAsrProfileJournalFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法记录保存状态，配置未保存；请重试'**
  String get settingsAsrProfileJournalFailed;

  /// No description provided for @settingsAsrProfileTestSuccess.
  ///
  /// In zh, this message translates to:
  /// **'服务接受测试音频并返回了文本'**
  String get settingsAsrProfileTestSuccess;

  /// No description provided for @settingsAsrProfileTestFailed.
  ///
  /// In zh, this message translates to:
  /// **'测试失败：{error}'**
  String settingsAsrProfileTestFailed(String error);

  /// No description provided for @settingsAsrProfileSecretUnconfirmed.
  ///
  /// In zh, this message translates to:
  /// **'凭据状态待确认，请重新保存该服务'**
  String get settingsAsrProfileSecretUnconfirmed;

  /// No description provided for @settingsAsrErrorFileRealtimeOnly.
  ///
  /// In zh, this message translates to:
  /// **'豆包文件转写失败，当前仅支持实时录音转写'**
  String get settingsAsrErrorFileRealtimeOnly;

  /// No description provided for @settingsAsrErrorFileNotSupported.
  ///
  /// In zh, this message translates to:
  /// **'该服务暂不支持本地文件转写'**
  String get settingsAsrErrorFileNotSupported;

  /// No description provided for @settingsAsrProfileDeleted.
  ///
  /// In zh, this message translates to:
  /// **'已删除服务配置。'**
  String get settingsAsrProfileDeleted;

  /// No description provided for @settingsAsrProfileDiscarded.
  ///
  /// In zh, this message translates to:
  /// **'已放弃未确认的更改。'**
  String get settingsAsrProfileDiscarded;

  /// No description provided for @settingsAsrProfileBlockedRetry.
  ///
  /// In zh, this message translates to:
  /// **'重试保存'**
  String get settingsAsrProfileBlockedRetry;

  /// No description provided for @settingsAsrProfileBlockedDiscard.
  ///
  /// In zh, this message translates to:
  /// **'放弃未确认更改'**
  String get settingsAsrProfileBlockedDiscard;

  /// No description provided for @settingsAsrProfileNoPending.
  ///
  /// In zh, this message translates to:
  /// **'没有待确认的保存。'**
  String get settingsAsrProfileNoPending;

  /// No description provided for @settingsAsrProfileBaseUrlRequired.
  ///
  /// In zh, this message translates to:
  /// **'请填写服务地址后再保存'**
  String get settingsAsrProfileBaseUrlRequired;

  /// No description provided for @settingsAsrOptionNoAuth.
  ///
  /// In zh, this message translates to:
  /// **'无需 API Key'**
  String get settingsAsrOptionNoAuth;

  /// No description provided for @settingsAsrProfileSelectTooltip.
  ///
  /// In zh, this message translates to:
  /// **'选择此服务'**
  String get settingsAsrProfileSelectTooltip;

  /// No description provided for @settingsAsrProfileSelectedTooltip.
  ///
  /// In zh, this message translates to:
  /// **'已选中'**
  String get settingsAsrProfileSelectedTooltip;

  /// No description provided for @asrHealthFailedNextStep.
  ///
  /// In zh, this message translates to:
  /// **'请检查配置并点击「重新检查服务」，或点击「发送测试音频」验证服务'**
  String get asrHealthFailedNextStep;

  /// No description provided for @asrHealthFailedWithNextStep.
  ///
  /// In zh, this message translates to:
  /// **'{reason}；下一步：{nextStep}'**
  String asrHealthFailedWithNextStep(String reason, String nextStep);

  /// No description provided for @settingsAsrModeOff.
  ///
  /// In zh, this message translates to:
  /// **'关闭'**
  String get settingsAsrModeOff;

  /// No description provided for @settingsAsrModeLocal.
  ///
  /// In zh, this message translates to:
  /// **'本地模型'**
  String get settingsAsrModeLocal;

  /// No description provided for @settingsAsrModeCloud.
  ///
  /// In zh, this message translates to:
  /// **'云端 / 自定义'**
  String get settingsAsrModeCloud;

  /// No description provided for @settingsAsrOffNote.
  ///
  /// In zh, this message translates to:
  /// **'当前已关闭语音转文字；已保存的历史文字稿不受影响。可随时切换到「本地模型」或「云端 / 自定义」重新开启。'**
  String get settingsAsrOffNote;

  /// No description provided for @settingsAsrLocalDownloadRecommended.
  ///
  /// In zh, this message translates to:
  /// **'一键下载推荐模型（{model} · ~{size}）'**
  String settingsAsrLocalDownloadRecommended(String model, String size);

  /// No description provided for @settingsAsrLocalSwitchDefault.
  ///
  /// In zh, this message translates to:
  /// **'改用推荐模型'**
  String get settingsAsrLocalSwitchDefault;

  /// No description provided for @settingsAsrManageModels.
  ///
  /// In zh, this message translates to:
  /// **'管理模型（已下载 {downloaded}/{total}）'**
  String settingsAsrManageModels(int downloaded, int total);

  /// No description provided for @settingsAsrManageModelsTitle.
  ///
  /// In zh, this message translates to:
  /// **'管理本地模型'**
  String get settingsAsrManageModelsTitle;

  /// No description provided for @settingsAsrAdvancedOptions.
  ///
  /// In zh, this message translates to:
  /// **'高级选项'**
  String get settingsAsrAdvancedOptions;

  /// No description provided for @settingsAsrAdvancedSettings.
  ///
  /// In zh, this message translates to:
  /// **'高级设置'**
  String get settingsAsrAdvancedSettings;

  /// No description provided for @settingsAsrLocalSelectModelHint.
  ///
  /// In zh, this message translates to:
  /// **'选择已下载模型'**
  String get settingsAsrLocalSelectModelHint;

  /// No description provided for @settingsAsrProviderBailian.
  ///
  /// In zh, this message translates to:
  /// **'阿里云百炼'**
  String get settingsAsrProviderBailian;

  /// No description provided for @settingsAsrUnsupportedProfile.
  ///
  /// In zh, this message translates to:
  /// **'不再支持的旧服务（可删除）'**
  String get settingsAsrUnsupportedProfile;

  /// No description provided for @settingsAsrEditProfileTitle.
  ///
  /// In zh, this message translates to:
  /// **'编辑服务'**
  String get settingsAsrEditProfileTitle;

  /// No description provided for @settingsAsrPrivacyShort.
  ///
  /// In zh, this message translates to:
  /// **'转写时音频会发送到 {host}；'**
  String settingsAsrPrivacyShort(String host);

  /// No description provided for @settingsAsrAutoSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'开启后录音时自动转写；关闭后仍可在录音库手动转写单条录音。日常主要用 Typeless 听写时建议关闭，以省电和节省配额。'**
  String get settingsAsrAutoSubtitle;

  /// No description provided for @settingsAsrAutoNoLocalModel.
  ///
  /// In zh, this message translates to:
  /// **'请先下载本地模型，再开启自动转写'**
  String get settingsAsrAutoNoLocalModel;

  /// No description provided for @settingsAsrAutoCredentialMissing.
  ///
  /// In zh, this message translates to:
  /// **'请先补全当前服务的凭据，再开启自动转写'**
  String get settingsAsrAutoCredentialMissing;

  /// No description provided for @detailShowTimestamps.
  ///
  /// In zh, this message translates to:
  /// **'显示时间戳'**
  String get detailShowTimestamps;

  /// No description provided for @detailHideTimestamps.
  ///
  /// In zh, this message translates to:
  /// **'隐藏时间戳'**
  String get detailHideTimestamps;

  /// No description provided for @detailCopyTimestamped.
  ///
  /// In zh, this message translates to:
  /// **'复制带时间戳文本'**
  String get detailCopyTimestamped;

  /// No description provided for @detailCopiedTimestamped.
  ///
  /// In zh, this message translates to:
  /// **'已复制带时间戳文本'**
  String get detailCopiedTimestamped;

  /// No description provided for @settingsAsrManageHotwords.
  ///
  /// In zh, this message translates to:
  /// **'管理热词词典（已启用 {enabled} 条）'**
  String settingsAsrManageHotwords(int enabled);

  /// No description provided for @hotwordsDialogTitle.
  ///
  /// In zh, this message translates to:
  /// **'管理热词词典'**
  String get hotwordsDialogTitle;

  /// No description provided for @hotwordsBudgetLabel.
  ///
  /// In zh, this message translates to:
  /// **'已用 {used} / {max} 字节'**
  String hotwordsBudgetLabel(int used, int max);

  /// No description provided for @hotwordsOverLimitNotice.
  ///
  /// In zh, this message translates to:
  /// **'已超出 2048 字节上限，{dropped} 条热词不会发送。'**
  String hotwordsOverLimitNotice(int dropped);

  /// No description provided for @hotwordsModelNote.
  ///
  /// In zh, this message translates to:
  /// **'仅 Qwen3-ASR 模型使用热词词典，其他模型会忽略。'**
  String get hotwordsModelNote;

  /// No description provided for @hotwordsSearchHint.
  ///
  /// In zh, this message translates to:
  /// **'搜索热词或备注'**
  String get hotwordsSearchHint;

  /// No description provided for @hotwordsAddTermLabel.
  ///
  /// In zh, this message translates to:
  /// **'热词'**
  String get hotwordsAddTermLabel;

  /// No description provided for @hotwordsAddTermHint.
  ///
  /// In zh, this message translates to:
  /// **'输入要提升识别率的名称或术语'**
  String get hotwordsAddTermHint;

  /// No description provided for @hotwordsAddNoteLabel.
  ///
  /// In zh, this message translates to:
  /// **'备注（可选）'**
  String get hotwordsAddNoteLabel;

  /// No description provided for @hotwordsAddNoteHint.
  ///
  /// In zh, this message translates to:
  /// **'用途或说明'**
  String get hotwordsAddNoteHint;

  /// No description provided for @hotwordsAddAction.
  ///
  /// In zh, this message translates to:
  /// **'添加'**
  String get hotwordsAddAction;

  /// No description provided for @hotwordsBulkLabel.
  ///
  /// In zh, this message translates to:
  /// **'批量粘贴（每行一个热词）'**
  String get hotwordsBulkLabel;

  /// No description provided for @hotwordsBulkHint.
  ///
  /// In zh, this message translates to:
  /// **'每行一个热词'**
  String get hotwordsBulkHint;

  /// No description provided for @hotwordsBulkAction.
  ///
  /// In zh, this message translates to:
  /// **'批量添加'**
  String get hotwordsBulkAction;

  /// No description provided for @hotwordsBulkAdded.
  ///
  /// In zh, this message translates to:
  /// **'已添加 {count} 条热词'**
  String hotwordsBulkAdded(int count);

  /// No description provided for @hotwordsEditAction.
  ///
  /// In zh, this message translates to:
  /// **'编辑'**
  String get hotwordsEditAction;

  /// No description provided for @hotwordsDeleteAction.
  ///
  /// In zh, this message translates to:
  /// **'删除'**
  String get hotwordsDeleteAction;

  /// No description provided for @hotwordsSaveAction.
  ///
  /// In zh, this message translates to:
  /// **'保存'**
  String get hotwordsSaveAction;

  /// No description provided for @hotwordsImportCsv.
  ///
  /// In zh, this message translates to:
  /// **'导入 CSV'**
  String get hotwordsImportCsv;

  /// No description provided for @hotwordsExportCsv.
  ///
  /// In zh, this message translates to:
  /// **'导出 CSV'**
  String get hotwordsExportCsv;

  /// No description provided for @hotwordsExportTemplateCsv.
  ///
  /// In zh, this message translates to:
  /// **'导出 CSV 模板'**
  String get hotwordsExportTemplateCsv;

  /// No description provided for @hotwordsTemplateExported.
  ///
  /// In zh, this message translates to:
  /// **'已导出 CSV 模板'**
  String get hotwordsTemplateExported;

  /// No description provided for @hotwordsImported.
  ///
  /// In zh, this message translates to:
  /// **'导入完成：新增 {added} 条，更新 {updated} 条，跳过 {skipped} 条，无效 {invalid} 条'**
  String hotwordsImported(int added, int updated, int skipped, int invalid);

  /// No description provided for @hotwordsExported.
  ///
  /// In zh, this message translates to:
  /// **'已导出 CSV 文件'**
  String get hotwordsExported;

  /// No description provided for @hotwordsExportFailed.
  ///
  /// In zh, this message translates to:
  /// **'导出 CSV 失败'**
  String get hotwordsExportFailed;

  /// No description provided for @hotwordsImportFailed.
  ///
  /// In zh, this message translates to:
  /// **'读取 CSV 失败'**
  String get hotwordsImportFailed;

  /// No description provided for @hotwordsSaveFailed.
  ///
  /// In zh, this message translates to:
  /// **'保存热词词典失败'**
  String get hotwordsSaveFailed;

  /// No description provided for @hotwordsEmpty.
  ///
  /// In zh, this message translates to:
  /// **'还没有热词，添加或导入 CSV 开始。'**
  String get hotwordsEmpty;

  /// No description provided for @hotwordsNoResults.
  ///
  /// In zh, this message translates to:
  /// **'没有匹配的热词'**
  String get hotwordsNoResults;

  /// No description provided for @hotwordsTermRequired.
  ///
  /// In zh, this message translates to:
  /// **'请输入热词'**
  String get hotwordsTermRequired;

  /// No description provided for @hotwordsDuplicate.
  ///
  /// In zh, this message translates to:
  /// **'热词已存在'**
  String get hotwordsDuplicate;

  /// No description provided for @hotwordsBulkEmpty.
  ///
  /// In zh, this message translates to:
  /// **'请输入至少一个热词'**
  String get hotwordsBulkEmpty;

  /// No description provided for @settingsAsrLocalDownloadSourceLabel.
  ///
  /// In zh, this message translates to:
  /// **'模型下载源'**
  String get settingsAsrLocalDownloadSourceLabel;

  /// No description provided for @settingsAsrLocalDownloadSourceAuto.
  ///
  /// In zh, this message translates to:
  /// **'自动（双源回退）'**
  String get settingsAsrLocalDownloadSourceAuto;

  /// No description provided for @settingsAsrLocalDownloadSourceModelScope.
  ///
  /// In zh, this message translates to:
  /// **'ModelScope'**
  String get settingsAsrLocalDownloadSourceModelScope;

  /// No description provided for @settingsAsrLocalDownloadSourceHuggingFace.
  ///
  /// In zh, this message translates to:
  /// **'Hugging Face'**
  String get settingsAsrLocalDownloadSourceHuggingFace;

  /// No description provided for @settingsAsrLocalDownloadSourceMirror.
  ///
  /// In zh, this message translates to:
  /// **'自定义镜像'**
  String get settingsAsrLocalDownloadSourceMirror;

  /// No description provided for @settingsAsrLocalDownloadSourceAutoHint.
  ///
  /// In zh, this message translates to:
  /// **'自动按语言优先尝试 ModelScope 或 Hugging Face，失败时自动回退另一来源。'**
  String get settingsAsrLocalDownloadSourceAutoHint;

  /// No description provided for @settingsAsrLocalChannelsLine.
  ///
  /// In zh, this message translates to:
  /// **'支持源：{channels}'**
  String settingsAsrLocalChannelsLine(String channels);

  /// No description provided for @settingsAsrLocalOfflineModelLabel.
  ///
  /// In zh, this message translates to:
  /// **'离线整段模型'**
  String get settingsAsrLocalOfflineModelLabel;

  /// No description provided for @settingsAsrLocalOfflineModelFollow.
  ///
  /// In zh, this message translates to:
  /// **'跟随当前模型'**
  String get settingsAsrLocalOfflineModelFollow;

  /// No description provided for @settingsAsrLocalOfflineModelHelp.
  ///
  /// In zh, this message translates to:
  /// **'转写已保存录音时优先使用所选模型；录音进行中保持当前实时模型不变。'**
  String get settingsAsrLocalOfflineModelHelp;

  /// No description provided for @settingsAsrLocalOfflineModelSaved.
  ///
  /// In zh, this message translates to:
  /// **'离线整段模型已更新：{name}'**
  String settingsAsrLocalOfflineModelSaved(String name);

  /// No description provided for @settingsAsrLocalDownloadSourceSaved.
  ///
  /// In zh, this message translates to:
  /// **'模型下载源已更新：{source}'**
  String settingsAsrLocalDownloadSourceSaved(String source);

  /// No description provided for @detailEmptyTranscribe.
  ///
  /// In zh, this message translates to:
  /// **'转写这段录音'**
  String get detailEmptyTranscribe;

  /// No description provided for @detailOfflineModelHintLocal.
  ///
  /// In zh, this message translates to:
  /// **'离线模型：{name}'**
  String detailOfflineModelHintLocal(String name);

  /// No description provided for @libraryDownloadAndTranscribe.
  ///
  /// In zh, this message translates to:
  /// **'下载并转写'**
  String get libraryDownloadAndTranscribe;

  /// No description provided for @libraryTranscribeSelected.
  ///
  /// In zh, this message translates to:
  /// **'批量转写'**
  String get libraryTranscribeSelected;

  /// No description provided for @libraryBatchTranscribePreparing.
  ///
  /// In zh, this message translates to:
  /// **'正在准备批量转写…'**
  String get libraryBatchTranscribePreparing;

  /// No description provided for @libraryBatchTranscribeStopping.
  ///
  /// In zh, this message translates to:
  /// **'正在停止批量转写…'**
  String get libraryBatchTranscribeStopping;

  /// No description provided for @libraryBatchTranscribeStoppingCurrentItem.
  ///
  /// In zh, this message translates to:
  /// **'正在停止…（当前项停止后结束）'**
  String get libraryBatchTranscribeStoppingCurrentItem;

  /// No description provided for @libraryBatchTranscribeDialogTitle.
  ///
  /// In zh, this message translates to:
  /// **'批量转写'**
  String get libraryBatchTranscribeDialogTitle;

  /// No description provided for @libraryBatchTranscribeDialogBodyMixed.
  ///
  /// In zh, this message translates to:
  /// **'所选的 {total} 个录音中，有 {existing} 个已有文字稿，{missing} 个尚未转写。'**
  String libraryBatchTranscribeDialogBodyMixed(
    int total,
    int existing,
    int missing,
  );

  /// No description provided for @libraryBatchTranscribeDialogBodyAllExisting.
  ///
  /// In zh, this message translates to:
  /// **'所选的 {total} 个录音均已有文字稿，重新转写将覆盖现有文字稿。'**
  String libraryBatchTranscribeDialogBodyAllExisting(int total);

  /// No description provided for @libraryBatchTranscribeMissingOnly.
  ///
  /// In zh, this message translates to:
  /// **'仅转写未转写项 ({count})'**
  String libraryBatchTranscribeMissingOnly(int count);

  /// No description provided for @libraryBatchTranscribeOverwriteAll.
  ///
  /// In zh, this message translates to:
  /// **'全部重新转写 ({count})'**
  String libraryBatchTranscribeOverwriteAll(int count);

  /// No description provided for @libraryBatchTranscribeStoppedSummary.
  ///
  /// In zh, this message translates to:
  /// **'已停止批量转写；已转写 {transcribed} 条'**
  String libraryBatchTranscribeStoppedSummary(int transcribed);

  /// No description provided for @libraryBatchTranscribeStoppedWithFailure.
  ///
  /// In zh, this message translates to:
  /// **'已停止批量转写；已转写 {transcribed} 条；{failed} 条失败（{reason}）'**
  String libraryBatchTranscribeStoppedWithFailure(
    int transcribed,
    int failed,
    String reason,
  );

  /// No description provided for @libraryBatchTranscribedCount.
  ///
  /// In zh, this message translates to:
  /// **'已转写 {transcribed} 条'**
  String libraryBatchTranscribedCount(int transcribed);

  /// No description provided for @libraryBatchTranscribedSkipped.
  ///
  /// In zh, this message translates to:
  /// **'已转写 {transcribed} 条；跳过 {skipped} 条已有文字稿'**
  String libraryBatchTranscribedSkipped(int transcribed, int skipped);

  /// No description provided for @libraryBatchTranscribedPending.
  ///
  /// In zh, this message translates to:
  /// **'已转写 {transcribed} 条；{pending} 条未完成'**
  String libraryBatchTranscribedPending(int transcribed, int pending);

  /// No description provided for @libraryBatchTranscribedSkippedPending.
  ///
  /// In zh, this message translates to:
  /// **'已转写 {transcribed} 条；跳过 {skipped} 条；{pending} 条未完成'**
  String libraryBatchTranscribedSkippedPending(
    int transcribed,
    int skipped,
    int pending,
  );

  /// No description provided for @libraryBatchTranscribedUnpersisted.
  ///
  /// In zh, this message translates to:
  /// **'{count} 条写入本地失败（未保存）'**
  String libraryBatchTranscribedUnpersisted(int count);

  /// No description provided for @libraryBatchTranscribedPartialNotice.
  ///
  /// In zh, this message translates to:
  /// **'注意：{notice}'**
  String libraryBatchTranscribedPartialNotice(String notice);

  /// No description provided for @libraryBatchTranscribedSummaryJoin.
  ///
  /// In zh, this message translates to:
  /// **'{first}；{second}'**
  String libraryBatchTranscribedSummaryJoin(String first, String second);

  /// No description provided for @settingsAsrRecheckService.
  ///
  /// In zh, this message translates to:
  /// **'重新检查服务'**
  String get settingsAsrRecheckService;

  /// No description provided for @settingsAsrLocalDownloadFirstTooltip.
  ///
  /// In zh, this message translates to:
  /// **'请先下载此模型，再设为当前模型'**
  String get settingsAsrLocalDownloadFirstTooltip;

  /// No description provided for @settingsAsrLocalActiveModelMissing.
  ///
  /// In zh, this message translates to:
  /// **'当前所选模型「{name}」尚未下载到本地，请先下载或改选其他已就绪模型'**
  String settingsAsrLocalActiveModelMissing(String name);

  /// No description provided for @settingsAsrLocalDownloadModelAction.
  ///
  /// In zh, this message translates to:
  /// **'下载 {name}（{size}）'**
  String settingsAsrLocalDownloadModelAction(String name, String size);

  /// No description provided for @settingsAsrLocalOfflineModelMissingOption.
  ///
  /// In zh, this message translates to:
  /// **'{name}（未下载）'**
  String settingsAsrLocalOfflineModelMissingOption(String name);

  /// No description provided for @settingsAsrLocalOfflineModelMissingNotice.
  ///
  /// In zh, this message translates to:
  /// **'当前离线整段模型「{name}」未下载，离线转写将无法使用；可下载该模型或重置为跟随当前模型。'**
  String settingsAsrLocalOfflineModelMissingNotice(String name);

  /// No description provided for @settingsAsrLocalOfflineModelResetFollow.
  ///
  /// In zh, this message translates to:
  /// **'重置为跟随当前模型'**
  String get settingsAsrLocalOfflineModelResetFollow;

  /// No description provided for @hotwordsCorruptBanner.
  ///
  /// In zh, this message translates to:
  /// **'热词词典文件已损坏或无法读取（已尝试备份），暂停自动覆盖。'**
  String get hotwordsCorruptBanner;

  /// No description provided for @hotwordsCorruptResetAction.
  ///
  /// In zh, this message translates to:
  /// **'重置并覆盖'**
  String get hotwordsCorruptResetAction;

  /// No description provided for @hotwordsCorruptResetDone.
  ///
  /// In zh, this message translates to:
  /// **'已重置热词词典文件'**
  String get hotwordsCorruptResetDone;

  /// No description provided for @hotwordsCorruptConfirmTitle.
  ///
  /// In zh, this message translates to:
  /// **'覆盖损坏的热词文件？'**
  String get hotwordsCorruptConfirmTitle;

  /// No description provided for @hotwordsCorruptConfirmBody.
  ///
  /// In zh, this message translates to:
  /// **'现有热词词典文件无法读取（已尝试备份）。继续保存将用当前列表覆盖原文件。'**
  String get hotwordsCorruptConfirmBody;

  /// No description provided for @hotwordsCorruptConfirmAction.
  ///
  /// In zh, this message translates to:
  /// **'确认覆盖'**
  String get hotwordsCorruptConfirmAction;

  /// No description provided for @hotwordsRetryLoadAction.
  ///
  /// In zh, this message translates to:
  /// **'重试加载'**
  String get hotwordsRetryLoadAction;

  /// No description provided for @hotwordsLoadFailedState.
  ///
  /// In zh, this message translates to:
  /// **'热词词典未加载，现有热词暂不可用。请重试加载，或重置后重新添加。'**
  String get hotwordsLoadFailedState;

  /// No description provided for @hotwordsReloadedAfterConflict.
  ///
  /// In zh, this message translates to:
  /// **'热词词典已在别处更新，已重新加载。请核对后重新操作。'**
  String get hotwordsReloadedAfterConflict;

  /// No description provided for @libraryAsrDestinationChangedTitle.
  ///
  /// In zh, this message translates to:
  /// **'转写服务已更改'**
  String get libraryAsrDestinationChangedTitle;

  /// No description provided for @libraryAsrDestinationSettingsChangedTitle.
  ///
  /// In zh, this message translates to:
  /// **'转写设置已更改'**
  String get libraryAsrDestinationSettingsChangedTitle;

  /// No description provided for @libraryAsrDestinationChangedBody.
  ///
  /// In zh, this message translates to:
  /// **'已暂停。原服务：{oldDestination}；新服务：{newDestination}。继续后将把剩余 {count} 个录音发送到新服务。'**
  String libraryAsrDestinationChangedBody(
    String oldDestination,
    String newDestination,
    int count,
  );

  /// No description provided for @libraryAsrDestinationSettingsChangedBody.
  ///
  /// In zh, this message translates to:
  /// **'已暂停。{destination} 的转写设置已更改（{changed}）。继续后将把剩余 {count} 个录音发送到新设置。'**
  String libraryAsrDestinationSettingsChangedBody(
    String destination,
    String changed,
    int count,
  );

  /// No description provided for @libraryAsrDestinationChangeJoin.
  ///
  /// In zh, this message translates to:
  /// **'{first}、{second}'**
  String libraryAsrDestinationChangeJoin(String first, String second);

  /// No description provided for @libraryAsrDestinationChangeModel.
  ///
  /// In zh, this message translates to:
  /// **'模型'**
  String get libraryAsrDestinationChangeModel;

  /// No description provided for @libraryAsrDestinationChangeMode.
  ///
  /// In zh, this message translates to:
  /// **'模式'**
  String get libraryAsrDestinationChangeMode;

  /// No description provided for @libraryAsrDestinationChangeCredentials.
  ///
  /// In zh, this message translates to:
  /// **'密钥'**
  String get libraryAsrDestinationChangeCredentials;

  /// No description provided for @libraryAsrDestinationChangeSettings.
  ///
  /// In zh, this message translates to:
  /// **'连接设置'**
  String get libraryAsrDestinationChangeSettings;

  /// No description provided for @libraryAsrDestinationContinue.
  ///
  /// In zh, this message translates to:
  /// **'继续转写到新服务'**
  String get libraryAsrDestinationContinue;

  /// No description provided for @libraryAsrDestinationCancelRemaining.
  ///
  /// In zh, this message translates to:
  /// **'取消剩余项'**
  String get libraryAsrDestinationCancelRemaining;

  /// No description provided for @libraryAsrDestinationOff.
  ///
  /// In zh, this message translates to:
  /// **'未启用'**
  String get libraryAsrDestinationOff;

  /// No description provided for @libraryAsrDestinationUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'当前配置不可用'**
  String get libraryAsrDestinationUnavailable;

  /// No description provided for @libraryAsrDestinationLocalHost.
  ///
  /// In zh, this message translates to:
  /// **'本机'**
  String get libraryAsrDestinationLocalHost;

  /// No description provided for @libraryAsrDestinationDefaultHost.
  ///
  /// In zh, this message translates to:
  /// **'服务默认地址'**
  String get libraryAsrDestinationDefaultHost;

  /// No description provided for @libraryAsrDestinationWithHost.
  ///
  /// In zh, this message translates to:
  /// **'{label}（{host}）'**
  String libraryAsrDestinationWithHost(String label, String host);

  /// No description provided for @detailTranscribePausedDestination.
  ///
  /// In zh, this message translates to:
  /// **'转写已暂停。原服务：{oldDestination}；新服务：{newDestination}。重新发起转写即可继续。'**
  String detailTranscribePausedDestination(
    String oldDestination,
    String newDestination,
  );

  /// No description provided for @detailTranscribePausedSettingsChanged.
  ///
  /// In zh, this message translates to:
  /// **'转写已暂停。{destination} 的转写设置已更改（{changed}）。重新发起转写即可继续。'**
  String detailTranscribePausedSettingsChanged(
    String destination,
    String changed,
  );

  /// No description provided for @settingsAsrErrorLocalEngineNotReady.
  ///
  /// In zh, this message translates to:
  /// **'本地转写引擎未在等待时间内就绪'**
  String get settingsAsrErrorLocalEngineNotReady;

  /// No description provided for @detailLiveTranscriptionIssueHint.
  ///
  /// In zh, this message translates to:
  /// **'实时转写未完成，录音已保存；可在录音页重新转写'**
  String get detailLiveTranscriptionIssueHint;

  /// No description provided for @settingsAsrLocalTruncatedNotice.
  ///
  /// In zh, this message translates to:
  /// **'本地引擎输出达到长度上限，文字稿可能不完整'**
  String get settingsAsrLocalTruncatedNotice;

  /// No description provided for @detailTranscriptPartialNotice.
  ///
  /// In zh, this message translates to:
  /// **'此文字稿为部分结果，可能不完整，可重新转写'**
  String get detailTranscriptPartialNotice;

  /// No description provided for @asrLocalKeptExistingTranscript.
  ///
  /// In zh, this message translates to:
  /// **'新的转写结果不完整，已保留原有完整文字稿'**
  String get asrLocalKeptExistingTranscript;

  /// No description provided for @libraryBatchTranscribedKeptExisting.
  ///
  /// In zh, this message translates to:
  /// **'保留原有完整文字稿 {count} 条'**
  String libraryBatchTranscribedKeptExisting(int count);

  /// No description provided for @wifiSheetPreparingHotspot.
  ///
  /// In zh, this message translates to:
  /// **'正在准备设备热点…'**
  String get wifiSheetPreparingHotspot;

  /// No description provided for @wifiSheetTitleVerifying.
  ///
  /// In zh, this message translates to:
  /// **'正在核对本地录音…'**
  String get wifiSheetTitleVerifying;

  /// No description provided for @wifiSheetVerifyingDetail.
  ///
  /// In zh, this message translates to:
  /// **'正在检查保存到本机的文件。'**
  String get wifiSheetVerifyingDetail;

  /// No description provided for @wifiResultTitleSaved.
  ///
  /// In zh, this message translates to:
  /// **'录音已保存'**
  String get wifiResultTitleSaved;

  /// No description provided for @wifiResultTitlePartial.
  ///
  /// In zh, this message translates to:
  /// **'部分录音已保存'**
  String get wifiResultTitlePartial;

  /// No description provided for @wifiResultTitleNotConfirmed.
  ///
  /// In zh, this message translates to:
  /// **'导出结果尚未确认'**
  String get wifiResultTitleNotConfirmed;

  /// No description provided for @wifiResultSummarySaved.
  ///
  /// In zh, this message translates to:
  /// **'已保存 {count} 个完整文件。'**
  String wifiResultSummarySaved(int count);

  /// No description provided for @wifiResultSummaryPartial.
  ///
  /// In zh, this message translates to:
  /// **'已保存 {saved} 个文件，{failed} 个文件未保存。'**
  String wifiResultSummaryPartial(int saved, int failed);

  /// No description provided for @wifiResultSummaryNotConfirmed.
  ///
  /// In zh, this message translates to:
  /// **'本次导出有 {count} 个文件的保存结果尚未确认。'**
  String wifiResultSummaryNotConfirmed(int count);

  /// No description provided for @wifiResultSummaryMixed.
  ///
  /// In zh, this message translates to:
  /// **'本次导出有 {count} 个文件未能完成保存校验。'**
  String wifiResultSummaryMixed(int count);

  /// No description provided for @wifiResultSummaryNoneSaved.
  ///
  /// In zh, this message translates to:
  /// **'本次导出没有保存任何文件。'**
  String get wifiResultSummaryNoneSaved;

  /// No description provided for @wifiResultReasonIntegrityFailed.
  ///
  /// In zh, this message translates to:
  /// **'{count} 个文件未通过完整性校验。'**
  String wifiResultReasonIntegrityFailed(int count);

  /// No description provided for @wifiResultReasonWavConversionFailed.
  ///
  /// In zh, this message translates to:
  /// **'{count} 个文件的 WAV 副本未能生成，原始文件已保存。'**
  String wifiResultReasonWavConversionFailed(int count);

  /// No description provided for @wifiResultReasonOwnershipUnconfirmed.
  ///
  /// In zh, this message translates to:
  /// **'{count} 个文件的归属暂时无法确认。'**
  String wifiResultReasonOwnershipUnconfirmed(int count);

  /// No description provided for @wifiResultReasonMissingOrUnusable.
  ///
  /// In zh, this message translates to:
  /// **'{count} 个文件没有保存到本机。'**
  String wifiResultReasonMissingOrUnusable(int count);

  /// No description provided for @wifiResultNextStepRetry.
  ///
  /// In zh, this message translates to:
  /// **'可以重新导出未保存的文件。'**
  String get wifiResultNextStepRetry;

  /// No description provided for @wifiResultNextStepCheckLibrary.
  ///
  /// In zh, this message translates to:
  /// **'请先检查本地录音库，再决定是否重新导出。'**
  String get wifiResultNextStepCheckLibrary;

  /// No description provided for @wifiResultNextStepOriginalsKept.
  ///
  /// In zh, this message translates to:
  /// **'原始录音已保存，可以照常使用。'**
  String get wifiResultNextStepOriginalsKept;

  /// No description provided for @wifiResultDetailsToggle.
  ///
  /// In zh, this message translates to:
  /// **'查看详细信息（{count}）'**
  String wifiResultDetailsToggle(int count);

  /// No description provided for @wifiResultDetailsColumnFile.
  ///
  /// In zh, this message translates to:
  /// **'文件名'**
  String get wifiResultDetailsColumnFile;

  /// No description provided for @wifiResultDetailsColumnStatus.
  ///
  /// In zh, this message translates to:
  /// **'状态'**
  String get wifiResultDetailsColumnStatus;

  /// No description provided for @wifiResultStatusIntegrityFailed.
  ///
  /// In zh, this message translates to:
  /// **'未通过完整性校验'**
  String get wifiResultStatusIntegrityFailed;

  /// No description provided for @wifiResultStatusWavConversionFailed.
  ///
  /// In zh, this message translates to:
  /// **'WAV 副本未生成'**
  String get wifiResultStatusWavConversionFailed;

  /// No description provided for @wifiResultStatusOwnershipUnconfirmed.
  ///
  /// In zh, this message translates to:
  /// **'归属待确认'**
  String get wifiResultStatusOwnershipUnconfirmed;

  /// No description provided for @wifiResultStatusMissingOrUnusable.
  ///
  /// In zh, this message translates to:
  /// **'未保存到本机'**
  String get wifiResultStatusMissingOrUnusable;

  /// No description provided for @wifiResultCopyDiagnostics.
  ///
  /// In zh, this message translates to:
  /// **'复制诊断信息'**
  String get wifiResultCopyDiagnostics;

  /// No description provided for @wifiResultDiagnosticsCopied.
  ///
  /// In zh, this message translates to:
  /// **'已复制诊断信息'**
  String get wifiResultDiagnosticsCopied;

  /// No description provided for @wifiResultViewLocal.
  ///
  /// In zh, this message translates to:
  /// **'查看本地录音'**
  String get wifiResultViewLocal;

  /// No description provided for @wifiSheetRetryExport.
  ///
  /// In zh, this message translates to:
  /// **'重试导出'**
  String get wifiSheetRetryExport;

  /// No description provided for @errorExportOwnershipUnconfirmed.
  ///
  /// In zh, this message translates to:
  /// **'未能确认导出文件的归属，请先检查本地录音库。'**
  String get errorExportOwnershipUnconfirmed;

  /// No description provided for @errorExportMissingOrUnusable.
  ///
  /// In zh, this message translates to:
  /// **'文件未能保存到本机，请重新导出。'**
  String get errorExportMissingOrUnusable;

  /// No description provided for @batchTaskDeviceDeletePreparing.
  ///
  /// In zh, this message translates to:
  /// **'正在准备删除设备录音…'**
  String get batchTaskDeviceDeletePreparing;

  /// No description provided for @batchTaskDeviceDeleteRunning.
  ///
  /// In zh, this message translates to:
  /// **'正在删除设备录音'**
  String get batchTaskDeviceDeleteRunning;

  /// No description provided for @batchTaskDeviceDeleteVerifying.
  ///
  /// In zh, this message translates to:
  /// **'正在核对设备录音清单…'**
  String get batchTaskDeviceDeleteVerifying;

  /// No description provided for @batchTaskItemSemantics.
  ///
  /// In zh, this message translates to:
  /// **'正在处理第 {index} 条，共 {total} 条'**
  String batchTaskItemSemantics(int index, int total);

  /// No description provided for @batchTaskDeviceDeleteSucceeded.
  ///
  /// In zh, this message translates to:
  /// **'已删除 {count} 条设备录音'**
  String batchTaskDeviceDeleteSucceeded(int count);

  /// No description provided for @batchTaskDeviceDeletePartial.
  ///
  /// In zh, this message translates to:
  /// **'已删除 {deleted} 条，{unconfirmed} 条尚未确认'**
  String batchTaskDeviceDeletePartial(int deleted, int unconfirmed);

  /// No description provided for @batchTaskDeviceDeletePartialHint.
  ///
  /// In zh, this message translates to:
  /// **'已保留未确认项'**
  String get batchTaskDeviceDeletePartialHint;

  /// No description provided for @batchTaskDeviceDeleteFailed.
  ///
  /// In zh, this message translates to:
  /// **'未能删除设备录音'**
  String get batchTaskDeviceDeleteFailed;

  /// No description provided for @batchTaskDeviceDeleteFailedLink.
  ///
  /// In zh, this message translates to:
  /// **'设备未连接或连接已中断，删除结果未知'**
  String get batchTaskDeviceDeleteFailedLink;

  /// No description provided for @batchTaskDeviceDeleteFailedLocked.
  ///
  /// In zh, this message translates to:
  /// **'有录音仍在保存或状态未明，请稍后再试'**
  String get batchTaskDeviceDeleteFailedLocked;

  /// No description provided for @batchTaskDeviceDeleteFailedUnconfirmed.
  ///
  /// In zh, this message translates to:
  /// **'设备未确认删除，录音仍保留在设备上'**
  String get batchTaskDeviceDeleteFailedUnconfirmed;

  /// No description provided for @batchTaskDeviceDeleteFailedBusy.
  ///
  /// In zh, this message translates to:
  /// **'设备忙，未删除任何录音，请稍后重试'**
  String get batchTaskDeviceDeleteFailedBusy;

  /// No description provided for @batchTaskLocalDeletePreparing.
  ///
  /// In zh, this message translates to:
  /// **'正在准备删除本地录音…'**
  String get batchTaskLocalDeletePreparing;

  /// No description provided for @batchTaskLocalDeleteRunning.
  ///
  /// In zh, this message translates to:
  /// **'正在删除本地录音'**
  String get batchTaskLocalDeleteRunning;

  /// No description provided for @batchTaskLocalDeleteFailed.
  ///
  /// In zh, this message translates to:
  /// **'未能删除 {count} 个录音'**
  String batchTaskLocalDeleteFailed(int count);

  /// No description provided for @batchTaskDownloadingLabel.
  ///
  /// In zh, this message translates to:
  /// **'正在下载… {label}'**
  String batchTaskDownloadingLabel(String label);

  /// No description provided for @batchTaskTranscribingLabel.
  ///
  /// In zh, this message translates to:
  /// **'正在转写… {label}'**
  String batchTaskTranscribingLabel(String label);

  /// No description provided for @libraryExitSelection.
  ///
  /// In zh, this message translates to:
  /// **'退出选择'**
  String get libraryExitSelection;

  /// No description provided for @libraryExitSelectionTaskContinues.
  ///
  /// In zh, this message translates to:
  /// **'退出选择，任务将继续'**
  String get libraryExitSelectionTaskContinues;

  /// No description provided for @libraryStorageUpdating.
  ///
  /// In zh, this message translates to:
  /// **'更新中…'**
  String get libraryStorageUpdating;

  /// No description provided for @detailCopySegment.
  ///
  /// In zh, this message translates to:
  /// **'复制此段'**
  String get detailCopySegment;

  /// No description provided for @detailCopied.
  ///
  /// In zh, this message translates to:
  /// **'已复制'**
  String get detailCopied;

  /// No description provided for @detailCopyFailed.
  ///
  /// In zh, this message translates to:
  /// **'复制失败，请重试'**
  String get detailCopyFailed;

  /// No description provided for @detailCopySegmentSemantics.
  ///
  /// In zh, this message translates to:
  /// **'复制第 {index} 段，时间 {time}'**
  String detailCopySegmentSemantics(int index, String time);
}

class _AppLocalizationsDelegate
    extends LocalizationsDelegate<AppLocalizations> {
  const _AppLocalizationsDelegate();

  @override
  Future<AppLocalizations> load(Locale locale) {
    return SynchronousFuture<AppLocalizations>(lookupAppLocalizations(locale));
  }

  @override
  bool isSupported(Locale locale) =>
      <String>['en', 'zh'].contains(locale.languageCode);

  @override
  bool shouldReload(_AppLocalizationsDelegate old) => false;
}

AppLocalizations lookupAppLocalizations(Locale locale) {
  // Lookup logic when only language code is specified.
  switch (locale.languageCode) {
    case 'en':
      return AppLocalizationsEn();
    case 'zh':
      return AppLocalizationsZh();
  }

  throw FlutterError(
    'AppLocalizations.delegate failed to load unsupported locale "$locale". This is likely '
    'an issue with the localizations generation tool. Please file an issue '
    'on GitHub with a reproducible sample app and the gen-l10n configuration '
    'that was used.',
  );
}
