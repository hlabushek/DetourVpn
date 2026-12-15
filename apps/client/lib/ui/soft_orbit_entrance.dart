import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:vector_graphics/vector_graphics.dart' show AssetBytesLoader;

import '../orbit_widgets.dart' show OrbitState, orbitAsset, orbitSphereAsset;
import 'motion.dart';
import 'orbit_contour.dart';

/// The approved colorful artwork with a one-shot decorative entrance.
/// Mount a new instance for a new entrance; rebuilds never replay it.
class SoftOrbitEntrance extends StatefulWidget {
  const SoftOrbitEntrance({super.key, this.height = 108, this.animate = true})
    : assert(height > 0 && height < double.infinity);

  static const motionDuration = Duration(milliseconds: 660);

  final double height;
  final bool animate;

  @override
  State<SoftOrbitEntrance> createState() => _SoftOrbitEntranceState();
}

class _SoftOrbitEntranceState extends State<SoftOrbitEntrance>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final _entrance = AnimationController(
    vsync: this,
    duration: SoftOrbitEntrance.motionDuration,
  );

  bool _began = false;
  bool _visibleMotion = false;
  late bool _foreground;

  @override
  void initState() {
    super.initState();
    final binding = WidgetsBinding.instance;
    final state = binding.lifecycleState;
    _foreground = state == null || state == AppLifecycleState.resumed;
    binding.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visibleMotion =
        !OrbitMotion.reduced(context) &&
        TickerMode.valuesOf(context).enabled &&
        ModalRoute.isCurrentOf(context) != false;
    _syncMotion();
  }

  @override
  void didUpdateWidget(SoftOrbitEntrance oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.animate != oldWidget.animate) _syncMotion();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _syncMotion();
  }

  void _syncMotion() {
    if (!widget.animate || !_foreground || !_visibleMotion) {
      // Finish instead of pausing so reopening the route, restoring the app
      // or disabling reduced motion will never replay this entrance.
      _began = true;
      if (_entrance.value != 1) _entrance.value = 1;
    } else if (!_began) {
      _began = true;
      _entrance.forward();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _entrance.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    // The splash borrows the colors, not the connected state or check mark.
    const palette = OrbitState.connected;
    final cloud = RepaintBoundary(
      child: SvgPicture(AssetBytesLoader(orbitAsset(palette, dark: dark))),
    );
    final sphere = RepaintBoundary(
      child: SvgPicture(
        AssetBytesLoader(orbitSphereAsset(palette, dark: dark)),
      ),
    );
    return IgnorePointer(
      child: ExcludeSemantics(
        child: LayoutBuilder(
          builder: (context, constraints) {
            // Match the existing OrbitBlob frame and SVG coordinate system.
            final width = math.min(constraints.maxWidth, widget.height * 4 / 3);
            final boxHeight = width * 3 / 4;
            final artworkSide = width * 1.12;
            return Center(
              child: SizedBox(
                width: width,
                height: boxHeight,
                child: ClipRect(
                  child: AnimatedBuilder(
                    animation: _entrance,
                    builder: (context, _) {
                      final progress = Curves.easeInOutSine.transform(
                        _entrance.value,
                      );
                      final position =
                          (orbitContourPosition(-.14 * (1 - progress)) -
                              const Offset(640, 640)) *
                          (artworkSide / 1280);
                      return Stack(
                        fit: StackFit.expand,
                        children: [
                          OverflowBox(
                            minWidth: artworkSide,
                            maxWidth: artworkSide,
                            minHeight: artworkSide,
                            maxHeight: artworkSide,
                            child: Opacity(
                              key: const Key('soft-orbit-entrance-cloud'),
                              opacity: .8 + .2 * progress,
                              child: Transform.scale(
                                scale: .96 + .04 * progress,
                                child: cloud,
                              ),
                            ),
                          ),
                          Center(
                            child: Transform.translate(
                              key: const Key('soft-orbit-entrance-sphere'),
                              offset: position,
                              child: SizedBox.square(
                                dimension: artworkSide * (206 / 1280),
                                child: sphere,
                              ),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}
