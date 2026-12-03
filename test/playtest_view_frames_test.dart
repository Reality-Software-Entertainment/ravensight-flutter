// Ravensight.playtestViewFrames: the ready-made frame provider (pause hook
// contract section 11). It captures the app's whole view as Flutter renders
// it, at the view's physical pixel size, as a PNG.
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ravensight/ravensight.dart';

int _be32(List<int> b, int at) => (b[at] << 24) | (b[at + 1] << 16) | (b[at + 2] << 8) | b[at + 3];

Future<PlaytestFrame?> _capture(WidgetTester tester) async {
  final pending = Ravensight.playtestViewFrames();
  await tester.pump();
  return tester.runAsync<PlaytestFrame?>(() => pending);
}

void main() {
  testWidgets('captures the whole view at its physical pixel size as a PNG', (tester) async {
    tester.view.physicalSize = const Size(320, 180);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const Directionality(
      textDirection: TextDirection.ltr,
      child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Expanded(child: ColoredBox(color: Color(0xFFFF0000))),
        Expanded(child: ColoredBox(color: Color(0xFF0000FF))),
      ]),
    ));
    final frame = await _capture(tester);
    expect(frame, isNotNull);
    expect(frame!.width, 320);
    expect(frame.height, 180);
    expect(frame.inLimits, isTrue);
    final png = frame.png;
    expect(png.sublist(0, 8), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
    expect(String.fromCharCodes(png.sublist(12, 16)), 'IHDR');
    expect(_be32(png, 16), 320);
    expect(_be32(png, 20), 180);
    // The picture is the view's: red on the left half, blue on the right.
    final pixels = await tester.runAsync(() async {
      final codec = await ui.instantiateImageCodec(Uint8List.fromList(png));
      final image = (await codec.getNextFrame()).image;
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      image.dispose();
      return data!;
    });
    int at(int x, int y) => pixels!.getUint32((y * 320 + x) * 4);
    expect(at(40, 90), 0xFF0000FF);
    expect(at(280, 90), 0x0000FFFF);
  });

  testWidgets('follows the view: a new size gives a new frame size', (tester) async {
    tester.view.physicalSize = const Size(200, 100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const ColoredBox(color: Color(0xFF00FF00)));
    final frame = await _capture(tester);
    expect([frame!.width, frame.height], [200, 100]);
  });

  testWidgets('a view of no size answers no frame', (tester) async {
    tester.view.physicalSize = Size.zero;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SizedBox());
    expect(await _capture(tester), isNull);
  });
}
