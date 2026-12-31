import '../cast/dlna_cast_service.dart';

enum ActivePlayerBackend { mpv, appleEdr, cast }

/// Owns event routing and remembers which local player was paused for casting.
class PlayerBackendCoordinator {
  ActivePlayerBackend _activeBackend = ActivePlayerBackend.mpv;
  ActivePlayerBackend _localBackendBeforeCast = ActivePlayerBackend.mpv;
  ActivePlayerBackend get activeBackend => _activeBackend;
  ActivePlayerBackend get localBackendBeforeCast => _localBackendBeforeCast;
  bool get isMpvActive => activeBackend == ActivePlayerBackend.mpv;
  bool get isAppleEdrActive => activeBackend == ActivePlayerBackend.appleEdr;
  bool get isCastActive => activeBackend == ActivePlayerBackend.cast;
  bool get acceptsMpvStreamEvents => isMpvActive && !localMediaChanged;
  bool get acceptsAppleEdrEvents => isAppleEdrActive;

  DlnaDevice? _castDevice;
  DlnaDevice? get castDevice => _castDevice;
  CastDeliveryMode _castMode = CastDeliveryMode.direct;
  CastDeliveryMode get castMode => _castMode;
  bool _isAirPlay = false;
  bool get isAirPlay => _isAirPlay;
  bool castBusy = false;
  bool castPlaying = false;
  String castMessage = '';
  bool _localMediaChanged = false;
  bool get localMediaChanged => _localMediaChanged;

  bool activateAppleEdr() {
    if (isCastActive) return false;
    _activeBackend = _localBackendBeforeCast = ActivePlayerBackend.appleEdr;
    return true;
  }

  void deactivateAppleEdrToMpv() {
    if (isAppleEdrActive) _activeBackend = ActivePlayerBackend.mpv;
    _localBackendBeforeCast = ActivePlayerBackend.mpv;
  }

  void enterCast({
    required DlnaDevice device,
    required CastDeliveryMode mode,
    bool isAirPlay = false,
  }) {
    if (!isCastActive) _localBackendBeforeCast = activeBackend;
    _activeBackend = ActivePlayerBackend.cast;
    _castDevice = device;
    _castMode = mode;
    _isAirPlay = isAirPlay;
  }

  void updateCastDevice(DlnaDevice device) {
    if (isCastActive) _castDevice = device;
  }

  // Opening locally consumes a pending reopen. Casting only changes the remote.
  void beginMediaOpen() => _localMediaChanged = isCastActive;

  void markLocalMediaChangedDuringCast() {
    if (isCastActive) _localMediaChanged = true;
  }

  ({ActivePlayerBackend restoredBackend, bool needsLocalReopen}) exitCast() {
    _castDevice = null;
    _isAirPlay = castBusy = castPlaying = false;
    castMessage = '';
    if (localMediaChanged) _localBackendBeforeCast = ActivePlayerBackend.mpv;
    _activeBackend = _localBackendBeforeCast;
    return (
      restoredBackend: activeBackend,
      needsLocalReopen: localMediaChanged,
    );
  }

  void consumeLocalMediaChanged() => _localMediaChanged = false;

  bool nativeEdrFailed = false;
  String? doviContainer;
  int? doviContainerProfile;
  String? appliedDoviShaderKey;
  String? mpvColorMatrix;
  String? mpvColorLevels;
  String? mpvPrimaries;
  String? mpvGamma;
  String? mpvPixelFormat;
  String? mpvHwPixelFormat;

  void resetDoviMediaState() {
    nativeEdrFailed = false;
    doviContainer = null;
    doviContainerProfile = null;
    appliedDoviShaderKey = null;
    mpvColorMatrix = mpvColorLevels = null;
    mpvPrimaries = mpvGamma = null;
    mpvPixelFormat = mpvHwPixelFormat = null;
  }
}
