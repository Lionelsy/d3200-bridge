part of '../recorder_controller.dart';

extension _RecorderControllerSettingsPlatform on RecorderController {
  /// 启动时读取持久化开关并把「开」落为真实服务：探测失败即回落关闭
  /// （内存态），文件里的 true 保留，下次启动再探测。
  Future<void> _loadAsrEnabled() {
    return _enqueueAsrOp(() async {
      // Local-only load: validates the URL and publishes unavailable/stopped so
      // the settings switch can render without a network probe or process spawn.
      try {
        final settings = await _asr.loadSettings();
        if (_asr.profilesLoaded) {
          _adoptAsrProfilesDocument(_asr.profilesDocument);
        }
        // The startup notify (when `_preferencesReady` flips) can land before
        // this local load finishes; without a notify here the offline
        // transcription entry would never appear until the next state change.
        if (!settings.enabled) {
          notifyListeners();
          return;
        }
        final activeProfile = _asr.activeProfile;
        if (activeProfile != null &&
            AsrLocalEngineProfile.matches(activeProfile)) {
          // On-demand local engine: restoring the persisted switch must not
          // probe or spawn the helper, but it must verify that the selected
          // model exists on disk before publishing `asrEnabled = true`.
          final availability = await _asr.checkLocalEngineModelReady(
            publishUnavailable: true,
          );
          if (!availability.available) {
            asrEnabled = false;
            notifyListeners();
            return;
          }
          asrEnabled = true;
          _asr.startLocalEngineOnDemand();
          notifyListeners();
          return;
        }
        final availability = await _asr.probe();
        if (!availability.available) {
          asrEnabled = false;
          notifyListeners();
          return;
        }
        asrEnabled = true;
        _asr.start();
        notifyListeners();
      } catch (error) {
        asrEnabled = false;
        stderr.writeln(
          '[Asr] startup restore failed: ${redactAsrSecretText('$error')}',
        );
        notifyListeners();
      }
    });
  }

  Future<void> _applyWindowPreferences({required bool initial}) async {
    try {
      await _windowPreferencesService.apply(
        silentStart: _silentStart,
        hideOnClose: _hideOnClose,
        initial: initial,
      );
    } catch (error) {
      // The window preference is best effort; a missing native channel must
      // not fail the settings save or recording path.
      debugPrint('[WindowPreferences] apply failed: $error');
    }
  }

  Future<void> _applyAudioProfile({bool persist = false}) async {
    final sink = audioProfileSink;
    if (sink != null) {
      await sink(audioProfile);
    } else {
      await BridgeService.instance.setProfile(audioProfile);
    }
    await _syncAudioProfileMenu();
    if (persist) await _persistSettings();
  }

  Future<void> _syncAudioProfileMenu() async {
    if (defaultTargetPlatform != TargetPlatform.macOS) return;
    try {
      await const MethodChannel('soundcore/menubar')
          .invokeMethod('updateAudioProfileMenu', audioProfile.id);
    } catch (error) {
      debugPrint('[AudioProfile] menu sync failed: $error');
    }
  }
}
