import 'dart:async' show StreamSubscription, unawaited;

import 'package:material_ui/material_ui.dart';

import 'lens_controller.dart';
import 'lens_energy_policy.dart';
import 'lens_models.dart';

/// Attachment lifecycle reported through [LensView.onStatus].
enum LensStatus {
  /// Attach request sent, native side not answered yet.
  attaching,

  /// Stream attached; the `Texture` is live.
  attached,

  /// Host app lacks screen-recording consent.
  denied,

  /// The watched window stopped sharing (closed/hidden).
  windowGone,

  /// Any other attach failure.
  error,
}

/// The lens pane (ADR 0010): a live, zero-copy `Texture` of ANY surface
/// agents act on — no webview, no frame bytes in Dart — with the presence
/// layer (per-agent pointers + receipt chips) drawn on top.
///
/// ```dart
/// final controller = LensController();
/// LensView(controller: controller, windowId: 42)
/// ```
class LensView extends StatefulWidget {
  /// Creates a lens pane for [windowId].
  const LensView({
    super.key,
    required this.controller,
    required this.windowId,
    this.energy = const LensEnergy(mode: LensEnergyMode.balanced),
    this.presences = const [],
    this.onStatus,
    this.borderRadius = 12,
    this.errorBuilder,
  });

  /// Shared controller bound to the plugin channel.
  final LensController controller;

  /// CG window number to capture.
  final int windowId;

  /// Energy profile applied at attach (and re-applied on change).
  final LensEnergy energy;

  /// Agent pointers for THIS surface — the host feeds them (from
  /// automation_presence polls or its own actor registry).
  final List<LensPresence> presences;

  /// Lifecycle callback for host receipts.
  final ValueChanged<LensStatus>? onStatus;

  /// Corner rounding of the pane.
  final double borderRadius;

  /// Custom error pane; defaults to the built-in consent/error card.
  final Widget Function(BuildContext, Object error)? errorBuilder;

  @override
  State<LensView> createState() => _LensViewState();
}

class _LensViewState extends State<LensView> {
  LensAttachment? _attachment;
  Object? _error;
  StreamSubscription<int>? _goneSub;

  @override
  void initState() {
    super.initState();
    unawaited(_attach());
  }

  @override
  void didUpdateWidget(covariant LensView old) {
    super.didUpdateWidget(old);
    if (old.windowId != widget.windowId) {
      _detachOld(old.windowId);
      unawaited(_attach());
    } else if (old.energy != widget.energy) {
      unawaited(widget.controller.setEnergy(widget.windowId, widget.energy));
    }
  }

  Future<void> _attach() async {
    if (_error != null) {
      setState(() => _error = null);
    }
    widget.onStatus?.call(LensStatus.attaching);
    try {
      final attachment = await widget.controller.attach(
        widget.windowId,
        energy: widget.energy,
      );
      if (!mounted) {
        await widget.controller.detach(widget.windowId);
        return;
      }
      _goneSub = widget.controller.onWindowGone
          .where((id) => id == widget.windowId)
          .listen((_) {
            unawaited(_onGone());
          });
      setState(() => _attachment = attachment);
      widget.onStatus?.call(LensStatus.attached);
    } on LensConsentException catch (e) {
      if (!mounted) return;
      setState(() => _error = e);
      widget.onStatus?.call(LensStatus.denied);
      // The native side reports failures as PlatformException or state
      // errors; everything lands in the same loud error pane.
      // ignore: avoid_catches_without_on_clauses
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e);
      widget.onStatus?.call(LensStatus.error);
    }
  }

  Future<void> _onGone() async {
    if (!mounted) return;
    setState(() => _attachment = null);
    widget.onStatus?.call(LensStatus.windowGone);
  }

  void _detachOld(int windowId) {
    unawaited(_goneSub?.cancel());
    _goneSub = null;
    unawaited(widget.controller.detach(windowId));
    _attachment = null;
  }

  @override
  void dispose() {
    unawaited(_goneSub?.cancel());
    final controller = widget.controller;
    final windowId = widget.windowId;
    final attached = _attachment != null;
    _attachment = null;
    if (attached) unawaited(controller.detach(windowId));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final error = _error;
    if (error != null) {
      if (widget.errorBuilder != null) {
        return widget.errorBuilder!(context, error);
      }
      return _LensFrame(
        borderRadius: widget.borderRadius,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                error is LensConsentException
                    ? Icons.visibility_off_outlined
                    : Icons.error_outline,
                size: 28,
                color: theme.colorScheme.error,
              ),
              const SizedBox(height: 8),
              Text(
                error is LensConsentException
                    ? 'Screen recording consent needed'
                    : 'Lens unavailable',
                style: theme.textTheme.titleSmall,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 4),
              Text(
                '$error',
                style: theme.textTheme.bodySmall,
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      );
    }
    final attachment = _attachment;
    final textureId = attachment?.textureId;
    return _LensFrame(
      borderRadius: widget.borderRadius,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (textureId == null)
            Center(child: Text('Attaching…', style: theme.textTheme.bodySmall))
          else
            AspectRatio(
              aspectRatio: attachment!.width / attachment.height,
              child: Texture(textureId: textureId),
            ),
          for (final presence in widget.presences)
            _PresenceMarker(presence: presence),
        ],
      ),
    );
  }
}

class _LensFrame extends StatelessWidget {
  const _LensFrame({required this.child, required this.borderRadius});

  final Widget child;
  final double borderRadius;

  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(borderRadius),
    child: ColoredBox(color: Colors.black, child: child),
  );
}

class _PresenceMarker extends StatelessWidget {
  const _PresenceMarker({required this.presence});

  final LensPresence presence;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Align(
      alignment: Alignment(
        (presence.x * 2 - 1).clamp(-1, 1).toDouble(),
        (presence.y * 2 - 1).clamp(-1, 1).toDouble(),
      ),
      child: FractionalTranslation(
        translation: const Offset(0.5, 0.5),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 12,
              height: 12,
              decoration: BoxDecoration(
                color: presence.color,
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                    color: presence.color.withValues(alpha: 0.5),
                    blurRadius: 4,
                  ),
                ],
              ),
            ),
            Container(
              margin: const EdgeInsets.only(top: 2),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: presence.color.withValues(alpha: 0.85),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    presence.label,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (presence.receipt != null)
                    Text(
                      presence.receipt!,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: Colors.white70,
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
