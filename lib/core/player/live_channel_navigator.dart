import 'dart:async';

import 'package:flutter/services.dart';

import '../models/live_models.dart';

/// Deterministic TV remote action mapped for fullscreen Live TV playback.
enum LiveRemoteAction {
  zapPrev,
  zapNext,
  openDrawer,
  toggleOsd,
  hideOsd,
  playPause,
  back,
  ignored,
}

class LiveChannelPosition {
  const LiveChannelPosition({
    required this.groupIndex,
    required this.channelIndex,
    required this.flatIndex,
    required this.totalCount,
    required this.group,
    required this.channel,
  });

  final int groupIndex;
  final int channelIndex;
  final int flatIndex;
  final int totalCount;
  final LiveGroup group;
  final LiveChannel channel;

  /// Concise OSD banner shown when zapping channels via TV remote.
  String get hudLabel {
    final numStr = (flatIndex + 1).toString().padLeft(2, '0');
    return '$numStr · ${channel.name}';
  }
}

/// Pure helper coordinating Live TV channel lookup, wrap-around zapping,
/// backup-line failover selection, and TV remote key routing (ensuring zero
/// conflict when the channel drawer, error card, or OSD control has focus).
abstract final class LiveChannelNavigator {
  static int? digitFromKey(LogicalKeyboardKey key) {
    final digit = key.keyId - LogicalKeyboardKey.digit0.keyId;
    if (digit >= 0 && digit <= 9) return digit;
    final pad = key.keyId - LogicalKeyboardKey.numpad0.keyId;
    return pad >= 0 && pad <= 9 ? pad : null;
  }

  static LiveChannelPosition? findByChannelNumber(
    List<LiveGroup> groups,
    int channelNumber,
  ) {
    if (channelNumber < 1) return null;
    var index = channelNumber - 1;
    for (final (i, group) in groups.indexed) {
      if (index < group.channels.length) {
        return LiveChannelPosition(
          groupIndex: i,
          channelIndex: index,
          flatIndex: channelNumber - 1,
          totalCount: groups.fold(0, (count, g) => count + g.channels.length),
          group: group,
          channel: group.channels[index],
        );
      }
      index -= group.channels.length;
    }
    return null;
  }

  static List<LiveChannelPosition> flatten(List<LiveGroup> groups) {
    final flat =
        <({int gIdx, int cIdx, LiveGroup group, LiveChannel channel})>[];
    for (var g = 0; g < groups.length; g++) {
      final group = groups[g];
      for (var c = 0; c < group.channels.length; c++) {
        flat.add((
          gIdx: g,
          cIdx: c,
          group: group,
          channel: group.channels[c],
        ));
      }
    }
    final total = flat.length;
    return [
      for (var i = 0; i < total; i++)
        LiveChannelPosition(
          groupIndex: flat[i].gIdx,
          channelIndex: flat[i].cIdx,
          flatIndex: i,
          totalCount: total,
          group: flat[i].group,
          channel: flat[i].channel,
        ),
    ];
  }

  /// Resolves the initial channel to auto-play: prefers exact
  /// `(groupName, channelName)` match, then `channelName` match across groups,
  /// and finally falls back to the first available channel.
  static LiveChannelPosition? resolveInitialChannel(
    List<LiveGroup> groups, {
    String preferredGroupName = '',
    String preferredChannelName = '',
  }) {
    final all = flatten(groups);
    if (all.isEmpty) return null;

    final chTarget = preferredChannelName.trim();
    final grpTarget = preferredGroupName.trim();
    if (chTarget.isNotEmpty) {
      if (grpTarget.isNotEmpty) {
        for (final pos in all) {
          if (pos.group.name.trim() == grpTarget &&
              pos.channel.name.trim() == chTarget) {
            return pos;
          }
        }
      }
      for (final pos in all) {
        if (pos.channel.name.trim() == chTarget) {
          return pos;
        }
      }
    }
    return all.first;
  }

  /// Steps by [delta] (`-1` for previous channel, `+1` for next channel) with
  /// wrap-around across all groups.
  static LiveChannelPosition? step(
    List<LiveGroup> groups, {
    required int groupIndex,
    required int channelIndex,
    required int delta,
  }) {
    final all = flatten(groups);
    if (all.isEmpty) return null;

    var curFlat = all.indexWhere(
      (p) => p.groupIndex == groupIndex && p.channelIndex == channelIndex,
    );
    if (curFlat < 0) curFlat = 0;
    final nextFlat = (curFlat + delta) % all.length;
    final safeFlat = nextFlat < 0 ? nextFlat + all.length : nextFlat;
    return all[safeFlat];
  }

  /// Picks the next untried backup line index for a live channel, returning
  /// `null` once every available line has been attempted (anti-loop guard).
  static int? nextFailoverLineIndex({
    required int totalLines,
    required int currentLineIndex,
    required Set<int> triedLineIndices,
  }) {
    if (totalLines <= 1) return null;
    for (var offset = 1; offset < totalLines; offset++) {
      final candidate = (currentLineIndex + offset) % totalLines;
      if (!triedLineIndices.contains(candidate)) {
        return candidate;
      }
    }
    return null;
  }

  static bool isMenuKey(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.contextMenu ||
      key == LogicalKeyboardKey.info ||
      key == LogicalKeyboardKey.tvContentsMenu ||
      key == LogicalKeyboardKey.mediaTopMenu;

  static bool _isOsdTraversalOrActivateKey(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.arrowLeft ||
      key == LogicalKeyboardKey.arrowRight ||
      key == LogicalKeyboardKey.arrowUp ||
      key == LogicalKeyboardKey.arrowDown ||
      key == LogicalKeyboardKey.select ||
      key == LogicalKeyboardKey.enter ||
      key == LogicalKeyboardKey.numpadEnter ||
      key == LogicalKeyboardKey.gameButtonA;

  /// Routes a hardware/TV remote key event during Live TV playback.
  ///
  /// - When [drawerOpen] is true: ignores all keys so the channel drawer owns D-Pad.
  /// - When [errorVisible] is true: ignores directional/select keys so the
  ///   error card buttons can be focused and activated by TV remote.
  /// - When [osdVisible] or [focusedOnOsdChild] is true: passes directional &
  ///   select keys through to OSD controls, while Back/Escape returns
  ///   [LiveRemoteAction.hideOsd] (when [osdVisible] is true) to dismiss OSD
  ///   and return focus cleanly to the player.
  /// - When OSD is hidden: Up/Down zaps channels, Left/OK opens the channel
  ///   drawer, and Right opens OSD and hands focus to OSD controls.
  static LiveRemoteAction routeLiveKey(
    LogicalKeyboardKey key, {
    required bool drawerOpen,
    required bool focusedOnOsdChild,
    bool osdVisible = false,
    bool errorVisible = false,
  }) {
    if (drawerOpen) return LiveRemoteAction.ignored;

    if (errorVisible) {
      if (isMenuKey(key)) return LiveRemoteAction.openDrawer;
      if (key == LogicalKeyboardKey.channelUp) return LiveRemoteAction.zapPrev;
      if (key == LogicalKeyboardKey.channelDown) {
        return LiveRemoteAction.zapNext;
      }
      if (key == LogicalKeyboardKey.escape ||
          key == LogicalKeyboardKey.browserBack ||
          key == LogicalKeyboardKey.goBack) {
        return LiveRemoteAction.back;
      }
      return LiveRemoteAction.ignored;
    }

    if (focusedOnOsdChild) {
      if (key == LogicalKeyboardKey.channelUp) return LiveRemoteAction.zapPrev;
      if (key == LogicalKeyboardKey.channelDown) {
        return LiveRemoteAction.zapNext;
      }
      if (key == LogicalKeyboardKey.escape ||
          key == LogicalKeyboardKey.browserBack ||
          key == LogicalKeyboardKey.goBack) {
        return osdVisible ? LiveRemoteAction.hideOsd : LiveRemoteAction.back;
      }
      if (_isOsdTraversalOrActivateKey(key)) {
        return LiveRemoteAction.ignored;
      }
      if (key == LogicalKeyboardKey.space ||
          key == LogicalKeyboardKey.mediaPlayPause) {
        return LiveRemoteAction.playPause;
      }
      return LiveRemoteAction.ignored;
    }

    if (key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.channelUp) {
      return LiveRemoteAction.zapPrev;
    }
    if (key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.channelDown) {
      return LiveRemoteAction.zapNext;
    }
    if (key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.gameButtonA ||
        key == LogicalKeyboardKey.arrowLeft ||
        isMenuKey(key)) {
      return LiveRemoteAction.openDrawer;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      return LiveRemoteAction.toggleOsd;
    }
    if (key == LogicalKeyboardKey.space ||
        key == LogicalKeyboardKey.mediaPlayPause) {
      return LiveRemoteAction.playPause;
    }
    if (key == LogicalKeyboardKey.escape ||
        key == LogicalKeyboardKey.browserBack ||
        key == LogicalKeyboardKey.goBack) {
      return LiveRemoteAction.back;
    }
    return LiveRemoteAction.ignored;
  }
}

class LiveDigitInputBuffer {
  LiveDigitInputBuffer({
    this.commitDelay = const Duration(milliseconds: 1200),
    this.maxDigits = 4,
    this.onCommit,
    this.onChanged,
  });

  final Duration commitDelay;
  final int maxDigits;
  final ValueChanged<int>? onCommit;
  final VoidCallback? onChanged;
  Timer? _timer;
  String _digits = '';
  String get digits => _digits;
  bool get hasDigits => _digits.isNotEmpty;

  void pushDigit(int digit) {
    if (digit < 0 || digit > 9) return;
    if (_digits.length >= maxDigits) _digits = '';
    _digits += digit.toString();
    _timer?.cancel();
    _timer = Timer(commitDelay, commitNow);
    onChanged?.call();
  }

  int? commitNow() {
    if (!hasDigits) return null;
    final number = int.parse(_digits);
    clear();
    onCommit?.call(number);
    return number;
  }

  void clear() {
    _timer?.cancel();
    if (!hasDigits) return;
    _digits = '';
    onChanged?.call();
  }

  void dispose() {
    _timer?.cancel();
    _digits = '';
  }
}

/// 180ms debouncer for rapid TV remote `ArrowUp/Down` & `ChannelUp/Down`
/// channel zapping so the OSD updates immediately on every press while stream
/// `open()` and last-channel persistence only execute once pressing settles.
class LiveZapDebouncer {
  LiveZapDebouncer({
    this.delay = const Duration(milliseconds: 180),
  });

  final Duration delay;
  Timer? _timer;

  bool get isPending => _timer?.isActive ?? false;

  void schedule(void Function() action) {
    _timer?.cancel();
    _timer = Timer(delay, action);
  }

  void cancel() {
    _timer?.cancel();
    _timer = null;
  }
}

enum VodRemoteAction {
  seekLeft,
  seekRight,
  playPause,
  prevEpisode,
  nextEpisode,
  focusOsd,
  openEpisodeDrawer,
  openMenu,
  volumeUp,
  volumeDown,
  hideOsd,
  back,
  ignored,
}

abstract final class VodRemoteNavigator {
  static VodRemoteAction routeVodKey(
    LogicalKeyboardKey key, {
    required bool isTvMode,
    required bool focusedOnOsdChild,
    required bool osdVisible,
    required bool isRepeat,
  }) {
    if (key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowRight) {
      if (focusedOnOsdChild) return VodRemoteAction.ignored;
      return key == LogicalKeyboardKey.arrowLeft
          ? VodRemoteAction.seekLeft
          : VodRemoteAction.seekRight;
    }
    if (isRepeat) return VodRemoteAction.ignored;
    if (key == LogicalKeyboardKey.mediaTrackPrevious ||
        key == LogicalKeyboardKey.channelUp) {
      return VodRemoteAction.prevEpisode;
    }
    if (key == LogicalKeyboardKey.mediaTrackNext ||
        key == LogicalKeyboardKey.channelDown) {
      return VodRemoteAction.nextEpisode;
    }
    if (key == LogicalKeyboardKey.escape ||
        key == LogicalKeyboardKey.browserBack ||
        key == LogicalKeyboardKey.goBack) {
      return focusedOnOsdChild && osdVisible
          ? VodRemoteAction.hideOsd
          : VodRemoteAction.back;
    }
    if (LiveChannelNavigator.isMenuKey(key)) {
      return isTvMode ? VodRemoteAction.focusOsd : VodRemoteAction.openMenu;
    }
    if (key == LogicalKeyboardKey.mediaPlayPause ||
        key == LogicalKeyboardKey.space) {
      return VodRemoteAction.playPause;
    }
    // The OSD owns both rows, including Up from the top row to dismiss.
    if (focusedOnOsdChild) return VodRemoteAction.ignored;
    if (key == LogicalKeyboardKey.arrowUp) {
      if (!isTvMode) return VodRemoteAction.volumeUp;
      return osdVisible ? VodRemoteAction.focusOsd : VodRemoteAction.openEpisodeDrawer;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      return isTvMode ? VodRemoteAction.focusOsd : VodRemoteAction.volumeDown;
    }
    if (key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.gameButtonA) {
      return VodRemoteAction.playPause;
    }
    return VodRemoteAction.ignored;
  }
}
