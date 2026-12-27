import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum MascotMood { idle, happy, syncing, sleepy }

const _presets = <String, List<Color>>{
  'Sky Blue': [Color(0xFF9BE0FF), Color(0xFF3D8BFF)],
  'Ocean': [Color(0xFF4FD6E8), Color(0xFF1B4FBF)],
  'Mint': [Color(0xFFB8F5DA), Color(0xFF22B98F)],
  'Sunset': [Color(0xFFFFCB85), Color(0xFFF0527A)],
  'Lavender': [Color(0xFFD9CCFF), Color(0xFF7C6CF0)],
  'Dark Slate': [Color(0xFF8A93B0), Color(0xFF39405C)],
};
const _eyes = ['Classic', 'Sleepy', 'Happy arcs', 'Wide'];
const _mouths = ['Smile', 'Grin', 'Neutral', 'Wink'];

class MascotStyle {
  String preset = 'Sky Blue';
  double? hue; // custom accent, overrides the preset
  int eyes = 0, mouth = 0;
  bool animate = true, saver = false;
  double blink = 1, look = 1; // how often

  List<Color> get colors => hue == null
      ? _presets[preset] ?? _presets['Sky Blue']!
      : [HSLColor.fromAHSL(1, hue!, .85, .78).toColor(), HSLColor.fromAHSL(1, hue!, .75, .52).toColor()];
}

final mascotStyle = ValueNotifier(MascotStyle());
Future<void>? _loading;

Future<void> loadMascot() => _loading ??= () async {
      final p = await SharedPreferences.getInstance();
      mascotStyle.value = MascotStyle()
        ..preset = p.getString('m_preset') ?? 'Sky Blue'
        ..hue = p.getDouble('m_hue')
        ..eyes = p.getInt('m_eyes') ?? 0
        ..mouth = p.getInt('m_mouth') ?? 0
        ..animate = p.getBool('m_anim') ?? true
        ..saver = p.getBool('m_saver') ?? false
        ..blink = p.getDouble('m_blink') ?? 1
        ..look = p.getDouble('m_look') ?? 1;
    }();

Future<void> _update(void Function(MascotStyle s) change) async {
  final old = mascotStyle.value;
  final s = MascotStyle()
    ..preset = old.preset
    ..hue = old.hue
    ..eyes = old.eyes
    ..mouth = old.mouth
    ..animate = old.animate
    ..saver = old.saver
    ..blink = old.blink
    ..look = old.look;
  change(s);
  mascotStyle.value = s;
  final p = await SharedPreferences.getInstance();
  await p.setString('m_preset', s.preset);
  s.hue == null ? await p.remove('m_hue') : await p.setDouble('m_hue', s.hue!);
  await p.setInt('m_eyes', s.eyes);
  await p.setInt('m_mouth', s.mouth);
  await p.setBool('m_anim', s.animate);
  await p.setBool('m_saver', s.saver);
  await p.setDouble('m_blink', s.blink);
  await p.setDouble('m_look', s.look);
}

class AuraCloudMascotIcon extends StatefulWidget {
  final double size;
  final MascotMood mood;
  final VoidCallback? onLongPress;
  const AuraCloudMascotIcon({super.key, this.size = 40, this.mood = MascotMood.idle, this.onLongPress});
  @override
  State<AuraCloudMascotIcon> createState() => _MascotState();
}

class _MascotState extends State<AuraCloudMascotIcon> with TickerProviderStateMixin {
  late final bob = AnimationController(vsync: this, duration: const Duration(milliseconds: 3200));
  late final blink = AnimationController(vsync: this, duration: const Duration(milliseconds: 90));
  late final gaze = AnimationController(vsync: this, duration: const Duration(milliseconds: 420));
  late final cheer = AnimationController(vsync: this, duration: const Duration(milliseconds: 260));
  final random = Random();
  Offset from = Offset.zero, to = Offset.zero;
  Timer? blinkTimer, lookTimer, cheerTimer;
  bool moving = false;

  Offset get eyesAt => Offset.lerp(from, to, Curves.easeInOutCubic.transform(gaze.value))!;

  @override
  void initState() {
    super.initState();
    loadMascot();
    cheer.value = widget.mood == MascotMood.happy ? 1 : 0;
    mascotStyle.addListener(_restart);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _restart();
  }

  @override
  void didUpdateWidget(AuraCloudMascotIcon old) {
    super.didUpdateWidget(old);
    if (old.mood != widget.mood) {
      widget.mood == MascotMood.happy ? cheer.forward() : cheer.reverse();
      _restart();
    }
  }

  /// Starts or stops everything to match the settings and the phone's reduce-motion switch.
  void _restart() {
    if (!mounted) return;
    final s = mascotStyle.value;
    moving = s.animate && !s.saver && !MediaQuery.of(context).disableAnimations;
    blinkTimer?.cancel();
    lookTimer?.cancel();
    if (moving) {
      if (!bob.isAnimating) bob.repeat();
      _planBlink();
      _planLook();
    } else {
      bob.value = 0;
      _lookAt(Offset.zero);
    }
    setState(() {});
  }

  void _planBlink() {
    final wait = (2200 + random.nextInt(2800)) ~/ mascotStyle.value.blink;
    blinkTimer = Timer(Duration(milliseconds: wait), () async {
      await _blink(twice: random.nextInt(5) == 0);
      if (mounted && moving) _planBlink();
    });
  }

  void _planLook() {
    final syncing = widget.mood == MascotMood.syncing;
    final wait = (syncing ? 700 : 1800 + random.nextInt(2600)) ~/ mascotStyle.value.look;
    lookTimer = Timer(Duration(milliseconds: wait), () {
      const spots = [Offset.zero, Offset(-1, 0), Offset(1, 0), Offset(0, -1), Offset(0, .45), Offset.zero];
      _lookAt(syncing ? Offset(to.dx > 0 ? -1 : 1, -.6) : spots[random.nextInt(spots.length)]);
      if (mounted && moving) _planLook();
    });
  }

  void _lookAt(Offset target) {
    from = eyesAt;
    to = target;
    gaze.forward(from: 0);
  }

  Future<void> _blink({bool twice = false}) async {
    for (var i = 0; i < (twice ? 2 : 1) && mounted; i++) {
      await blink.forward(from: 0);
      if (mounted) await blink.reverse();
    }
  }

  /// Tap: a random little reaction. Works even with idle motion off.
  void _poke() {
    switch (random.nextInt(3)) {
      case 0:
        _blink(twice: true);
      case 1:
        _lookAt(Offset(random.nextBool() ? 1 : -1, -.5));
      default:
        cheer.forward();
    }
    cheerTimer?.cancel();
    cheerTimer = Timer(const Duration(milliseconds: 1200), () {
      if (!mounted) return;
      if (widget.mood != MascotMood.happy) cheer.reverse();
      _lookAt(Offset.zero);
    });
  }

  @override
  void dispose() {
    mascotStyle.removeListener(_restart);
    blinkTimer?.cancel();
    lookTimer?.cancel();
    cheerTimer?.cancel();
    bob.dispose();
    blink.dispose();
    gaze.dispose();
    cheer.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
        label: 'AuraCloud mascot',
        button: true,
        child: GestureDetector(
          onTap: _poke,
          onLongPress: widget.onLongPress,
          child: RepaintBoundary(
            child: AnimatedBuilder(
              animation: Listenable.merge([bob, blink, gaze, cheer, mascotStyle]),
              builder: (_, __) => CustomPaint(
                size: Size.square(widget.size),
                painter: _MascotPainter(mascotStyle.value, widget.mood, sin(bob.value * 2 * pi), blink.value, eyesAt, cheer.value),
              ),
            ),
          ),
        ),
      );
}

class _MascotPainter extends CustomPainter {
  final MascotStyle style;
  final MascotMood mood;
  final double breath, blink, cheer;
  final Offset look;
  _MascotPainter(this.style, this.mood, this.breath, this.blink, this.look, this.cheer);

  static const ink = Color(0xFF17224D);

  Paint _line(double width) => Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = width
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round
    ..color = ink;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 100); // everything below is drawn on a 100 x 100 grid
    canvas.translate(50, 54 + breath * 1.8);
    canvas.scale(1 + breath * .012, 1 - breath * .012);
    canvas.translate(-50, -54);

    Path circle(double x, double y, double r) => Path()..addOval(Rect.fromCircle(center: Offset(x, y), radius: r));
    var cloud = Path()..addRRect(RRect.fromLTRBR(5, 44, 95, 88, const Radius.circular(22)));
    for (final part in [circle(32, 46, 23), circle(60, 38, 28), circle(76, 54, 18)]) {
      cloud = Path.combine(PathOperation.union, cloud, part);
    }
    final fill = Paint()
      ..shader = LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: style.colors)
          .createShader(const Rect.fromLTWH(0, 0, 100, 100));
    canvas.drawPath(cloud, fill);
    canvas.drawPath(cloud, _line(4));
    canvas.drawArc(const Rect.fromLTWH(40, 16, 40, 34), 3.6, 1.5, false, _line(4.5)..color = Colors.white70);

    final sleepy = mood == MascotMood.sleepy;
    final wink = style.mouth == 3 && mood == MascotMood.idle;
    for (final x in [37.0, 63.0]) {
      final centre = Offset(x, 55);
      if (style.eyes == 2 || (wink && x > 50)) {
        canvas.drawArc(Rect.fromCenter(center: centre.translate(0, 3), width: 17, height: 14), pi, pi, false, _line(4));
        continue;
      }
      final big = style.eyes == 3 ? 1.18 : 1.0;
      final eye = Rect.fromCenter(center: centre, width: 17 * big, height: 21 * big);
      canvas.drawOval(eye, Paint()..color = Colors.white);
      canvas.save();
      canvas.clipPath(Path()..addOval(eye));
      final pupil = centre + Offset(look.dx * 3.4, look.dy * 4);
      canvas.drawCircle(pupil, 5.6 * big, Paint()..color = ink);
      canvas.drawCircle(pupil.translate(-2, -2.2), 1.9, Paint()..color = Colors.white);
      final rest = sleepy || style.eyes == 1 ? .48 : 0.0;
      final lid = rest + (1 - rest) * blink;
      if (lid > 0) {
        final edge = eye.top + eye.height * lid;
        canvas.drawRect(Rect.fromLTRB(eye.left, eye.top, eye.right, edge), Paint()..color = style.colors.last);
        canvas.drawLine(Offset(eye.left, edge), Offset(eye.right, edge), _line(3));
      }
      canvas.restore();
      canvas.drawOval(eye, _line(2.8));
    }

    final happy = max(cheer, style.mouth == 1 && !sleepy ? 1.0 : 0.0);
    if (mood == MascotMood.syncing && happy < .5) {
      canvas.drawOval(const Rect.fromLTWH(46, 70, 8, 9), Paint()..color = ink);
    } else if (happy > .5) {
      final mouth = Path()
        ..moveTo(38, 70)
        ..quadraticBezierTo(50, 70 + 24 * happy, 62, 70)
        ..close();
      canvas.drawPath(mouth, Paint()..color = ink);
      canvas.drawCircle(const Offset(50, 78), 3.5, Paint()..color = const Color(0xFFFF7D93));
    } else {
      final curve = sleepy || style.mouth == 2 ? 0.5 : 8.0 + happy * 6;
      canvas.drawPath(Path()..moveTo(42, 72)..quadraticBezierTo(50, 72 + curve, 58, 72), _line(3.4));
    }
  }

  @override
  bool shouldRepaint(_MascotPainter old) =>
      old.breath != breath || old.blink != blink || old.look != look || old.cheer != cheer || old.style != style || old.mood != mood;
}

class MascotScreen extends StatefulWidget {
  const MascotScreen({super.key});
  @override
  State<MascotScreen> createState() => _MascotScreenState();
}

class _MascotScreenState extends State<MascotScreen> {
  MascotMood mood = MascotMood.idle;

  Widget _chips(List<String> names, int chosen, void Function(int) pick) => Wrap(spacing: 8, children: [
        for (var i = 0; i < names.length; i++) ChoiceChip(label: Text(names[i]), selected: i == chosen, onSelected: (_) => pick(i)),
      ]);

  Widget _title(String text) =>
      Padding(padding: const EdgeInsets.only(top: 16, bottom: 6), child: Text(text, style: Theme.of(context).textTheme.titleMedium));

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Mascot')),
        body: ValueListenableBuilder(
          valueListenable: mascotStyle,
          builder: (_, s, __) => ListView(padding: const EdgeInsets.all(16), children: [
            Center(child: AuraCloudMascotIcon(size: 180, mood: mood)),
            const Center(child: Text('Tap the cloud to test a reaction')),
            _title('Preview mood'),
            _chips(const ['Idle', 'Uploading', 'Syncing', 'Paused'], mood.index, (i) => setState(() => mood = MascotMood.values[i])),
            _title('Cloud color'),
            _chips(_presets.keys.toList(), s.hue == null ? _presets.keys.toList().indexOf(s.preset) : -1,
                (i) => _update((x) => x..preset = _presets.keys.elementAt(i)..hue = null)),
            const Padding(padding: EdgeInsets.only(top: 8), child: Text('Custom accent')),
            Slider(max: 360, value: s.hue ?? 210, onChanged: (v) => _update((x) => x.hue = v)),
            _title('Eyes'),
            _chips(_eyes, s.eyes, (i) => _update((x) => x.eyes = i)),
            _title('Mouth'),
            _chips(_mouths, s.mouth, (i) => _update((x) => x.mouth = i)),
            _title('Motion'),
            SwitchListTile(title: const Text('Idle animations'), value: s.animate, onChanged: (v) => _update((x) => x.animate = v)),
            SwitchListTile(
              title: const Text('Reduced motion / battery saver'),
              subtitle: const Text('Keeps the cloud still; taps still work'),
              value: s.saver,
              onChanged: (v) => _update((x) => x.saver = v),
            ),
            const Text('Blink frequency'),
            Slider(min: .5, max: 2, value: s.blink, onChanged: (v) => _update((x) => x.blink = v)),
            const Text('Look-around frequency'),
            Slider(min: .5, max: 2, value: s.look, onChanged: (v) => _update((x) => x.look = v)),
          ]),
        ),
      );
}
