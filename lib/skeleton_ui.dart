part of 'music_ui.dart';

// Skeleton placeholders: grey shapes laid out like the content that is
// loading, so the screen keeps its layout and the rows fill in where the
// listener is already looking. Small loaders inside buttons and real progress
// bars stay as they are.

/// Sweeps one soft highlight across every bone in [child]. With reduced
/// motion the bones hold still.
class _Shimmer extends StatefulWidget {
  const _Shimmer({required this.child});

  final Widget child;

  @override
  State<_Shimmer> createState() => _ShimmerState();
}

class _ShimmerState extends State<_Shimmer>
    with SingleTickerProviderStateMixin {
  late final _sweep = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1300),
  );
  bool _still = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _still = MediaQuery.disableAnimationsOf(context);
    if (_still) {
      _sweep.stop();
    } else if (!_sweep.isAnimating) {
      _sweep.repeat();
    }
  }

  @override
  void dispose() {
    _sweep.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bones = Semantics(
      label: 'Loading',
      child: ExcludeSemantics(child: widget.child),
    );
    if (_still) return bones;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final shine = Colors.white.withValues(alpha: dark ? 0.06 : 0.5);
    return AnimatedBuilder(
      animation: _sweep,
      child: bones,
      builder: (context, child) => ShaderMask(
        blendMode: BlendMode.srcATop,
        shaderCallback: (bounds) => LinearGradient(
          colors: [
            shine.withValues(alpha: 0),
            shine,
            shine.withValues(alpha: 0),
          ],
          stops: const [0.35, 0.5, 0.65],
          transform: _SweepTransform(_sweep.value),
        ).createShader(bounds),
        child: child,
      ),
    );
  }
}

class _SweepTransform extends GradientTransform {
  const _SweepTransform(this.progress);

  final double progress;

  @override
  Matrix4 transform(Rect bounds, {TextDirection? textDirection}) =>
      Matrix4.translationValues(bounds.width * (progress * 2 - 1), 0, 0);
}

/// One grey placeholder shape.
class _Bone extends StatelessWidget {
  const _Bone({
    this.width,
    required this.height,
    this.radius = 6,
    this.circle = false,
  });

  final double? width, height;
  final double radius;
  final bool circle;

  @override
  Widget build(BuildContext context) => Container(
    width: width,
    height: height,
    decoration: BoxDecoration(
      // A tint of the text colour reads on both the white and black themes.
      color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.09),
      shape: circle ? BoxShape.circle : BoxShape.rectangle,
      borderRadius: circle ? null : BorderRadius.circular(radius),
    ),
  );
}

/// A bone [factor] of the available width, left aligned.
Widget _boneLine(double factor, double height) => FractionallySizedBox(
  alignment: Alignment.centerLeft,
  widthFactor: factor,
  child: _Bone(height: height),
);

/// Song rows shaped like [SongTile]: cover, title and details. [heading]
/// adds a section title above them; [round] covers stand for artists; without
/// [thumb] the rows match plain title and subtitle lists.
class _SongRowsSkeleton extends StatelessWidget {
  const _SongRowsSkeleton({
    super.key,
    this.count = 6,
    this.thumb = true,
    this.round = false,
    this.heading = false,
  });

  final int count;
  final bool thumb, round, heading;

  static const _titles = [0.62, 0.48, 0.7, 0.55, 0.42, 0.66, 0.5, 0.58];
  static const _details = [0.36, 0.3, 0.42, 0.28, 0.34, 0.4, 0.26, 0.32];

  @override
  Widget build(BuildContext context) => _Shimmer(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (heading) const _HeadingBones(),
        for (var i = 0; i < count; i++)
          SizedBox(
            height: 72,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Row(
                children: [
                  if (thumb) ...[
                    _Bone(width: 44, height: 44, radius: 10, circle: round),
                    const SizedBox(width: 16),
                  ],
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _boneLine(_titles[i % _titles.length], 12),
                        const SizedBox(height: 8),
                        _boneLine(_details[i % _details.length], 10),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    ),
  );
}

/// A section title and subtitle, as drawn by [_feedHeading].
class _HeadingBones extends StatelessWidget {
  const _HeadingBones();

  @override
  Widget build(BuildContext context) => const Padding(
    padding: EdgeInsets.fromLTRB(20, 20, 20, 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _Bone(width: 160, height: 16),
        SizedBox(height: 8),
        _Bone(width: 104, height: 10),
      ],
    ),
  );
}

/// A Home carousel shaped like [_SpotifySection]: heading and song cards.
class _CardsSkeleton extends StatelessWidget {
  const _CardsSkeleton();

  @override
  Widget build(BuildContext context) => _Shimmer(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _HeadingBones(),
        SizedBox(
          height: 195,
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            physics: const NeverScrollableScrollPhysics(),
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var i = 0; i < 4; i++)
                  Padding(
                    padding: const EdgeInsets.only(right: 14),
                    child: SizedBox(
                      width: 142,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const _Bone(width: 142, height: 142, radius: 12),
                          const SizedBox(height: 10),
                          _Bone(width: i.isEven ? 112 : 92, height: 12),
                          const SizedBox(height: 6),
                          _Bone(width: i.isEven ? 72 : 84, height: 10),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    ),
  );
}

/// Fills a screen area with [child] bones that never scroll or overflow.
class _SkeletonArea extends StatelessWidget {
  const _SkeletonArea({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => ListView(
    physics: const NeverScrollableScrollPhysics(),
    padding: EdgeInsets.zero,
    children: [child],
  );
}

/// Lyrics lines while the words load, spaced like the timed lyrics list.
class _LyricsSkeleton extends StatelessWidget {
  const _LyricsSkeleton();

  static const _lines = [0.78, 0.6, 0.86, 0.52, 0.72, 0.64, 0.8, 0.46];

  @override
  Widget build(BuildContext context) => ListView(
    physics: const NeverScrollableScrollPhysics(),
    padding: const EdgeInsets.symmetric(vertical: 80),
    children: [
      _Shimmer(
        child: Column(
          children: [
            for (final line in _lines)
              SizedBox(
                height: 88,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 24,
                    vertical: 8,
                  ),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: _boneLine(line, 22),
                  ),
                ),
              ),
          ],
        ),
      ),
    ],
  );
}

/// A preview card while the previews load: cover, names and controls.
class _PreviewSkeleton extends StatelessWidget {
  const _PreviewSkeleton();

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final cover = math
          .min(box.maxWidth - 48, box.maxHeight * 0.45)
          .clamp(80.0, 320.0);
      return Center(
        child: SingleChildScrollView(
          physics: const NeverScrollableScrollPhysics(),
          padding: const EdgeInsets.all(24),
          child: _Shimmer(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _Bone(width: cover, height: cover, radius: cover * 0.22),
                const SizedBox(height: 24),
                const _Bone(width: 200, height: 22),
                const SizedBox(height: 10),
                const _Bone(width: 120, height: 14),
                const SizedBox(height: 18),
                const _Bone(width: 220, height: 12),
                const SizedBox(height: 22),
                const Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 16,
                  runSpacing: 12,
                  children: [
                    _Bone(width: 40, height: 40, circle: true),
                    _Bone(width: 40, height: 40, circle: true),
                    _Bone(width: 40, height: 40, circle: true),
                    _Bone(width: 140, height: 40, radius: 20),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}
