import 'dart:convert';

import 'package:comandos_mobile/features/projects/project_badge.dart';
import 'package:comandos_mobile/features/projects/project_icons.dart';
import 'package:comandos_mobile/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';

// «H · como Android» (crates/comandos-web-view/src/session_feed.rs `project_icon`,
// `.proj-ic.full` / `.proj-ic.bare` in index_page.css): every project icon is a
// rounded square with a 30 % corner radius; a full icon covers it edge to edge, a
// bare logo sits at 78 % on the project's color mixed 26 % into #10141D.

/// A 1×1 PNG.
const String _png =
    'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
final String _svg =
    'data:image/svg+xml;base64,${base64Encode(utf8.encode('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 4 4"><rect width="4" height="4" fill="#39752e"/></svg>'))}';

const Color _mono = Color(0xFF556677);
const Color _tint = Color(0xFFC9D400);
const Color _ground = Color(0xFF10141D);

const ProjectLook _full = ProjectLook(key: 'k1', project: 'Relotto', letters: 'RE', mono: _mono, tint: _tint);
const ProjectLook _bare = ProjectLook(key: 'k2', project: 'Meta', letters: 'ME', mono: _mono, tint: _tint, full: false);

Widget _host(Widget child) => MaterialApp(theme: buildTheme(), home: Scaffold(body: Center(child: child)));

final Finder _img = find.byKey(const ValueKey<String>('proj-img'));
final Finder _bareBox = find.byKey(const ValueKey<String>('proj-bare'));

void main() {
  group('parsing `full`', () {
    Map<String, Object?> json([bool? full]) => <String, Object?>{
          'k': 'k1',
          'project': 'Relotto',
          'letters': 'RE',
          'mono': '#556677',
          'tint': '#c9d400',
          'full': ?full,
        };

    test('true → full', () {
      expect(ProjectLook.tryParse(json(true))!.full, isTrue);
    });

    test('false → a bare logo', () {
      expect(ProjectLook.tryParse(json(false))!.full, isFalse);
    });

    test('missing (an older server) → full', () {
      expect(json().containsKey('full'), isFalse);
      expect(ProjectLook.tryParse(json())!.full, isTrue);
      expect(const ProjectLook().full, isTrue);
    });

    test('a look that turns bare is a different look', () {
      expect(ProjectLook.tryParse(json(true)), isNot(ProjectLook.tryParse(json(false))));
      expect(ProjectLook.tryParse(json(true)), ProjectLook.tryParse(json()));
      expect(ProjectLook.tryParse(json(true)).hashCode, ProjectLook.tryParse(json()).hashCode);
    });
  });

  group('the 30 % radius', () {
    test('in whole pixels like the web: 20 → 6, 32 → 10', () {
      expect(projectRadius(20), 6);
      expect(projectRadius(32), 10);
    });

    for (final double size in <double>[20, 32]) {
      testWidgets('$size px: the icon, the letters and the halo share it', (WidgetTester tester) async {
        final BorderRadius r = BorderRadius.circular(projectRadius(size));
        await tester.pumpWidget(_host(ProjectBadge(size: size, look: _full, image: ProjectImage.fromDataUrl(_png))));
        expect(tester.widget<ClipRRect>(_img).borderRadius, r);
        final DecoratedBox halo = tester.widget(find.byKey(const ValueKey<String>('proj-halo')));
        expect((halo.decoration as BoxDecoration).borderRadius, r);

        await tester.pumpWidget(_host(ProjectBadge(size: size, look: _full.copyWithoutKey())));
        final Container letters = tester.widget(find.byKey(const ValueKey<String>('proj-letters')));
        expect((letters.decoration! as BoxDecoration).borderRadius, r);
        expect((letters.decoration! as BoxDecoration).color, _mono, reason: 'letters stay on their mono color');
      });
    }
  });

  group('a full icon', () {
    testWidgets('a PNG covers the square edge to edge, no colored ground', (WidgetTester tester) async {
      await tester.pumpWidget(_host(ProjectBadge(size: 32, look: _full, image: ProjectImage.fromDataUrl(_png))));
      final Image image = tester.widget(find.descendant(of: _img, matching: find.byType(Image)));
      expect(image.fit, BoxFit.cover);
      expect(image.width, 32);
      expect(image.height, 32);
      expect(_bareBox, findsNothing);
      expect(tester.getSize(_img), const Size(32, 32));
    });

    testWidgets('an SVG covers it too', (WidgetTester tester) async {
      await tester.pumpWidget(_host(ProjectBadge(size: 20, look: _full, image: ProjectImage.fromDataUrl(_svg))));
      final SvgPicture svg = tester.widget(find.byType(SvgPicture));
      expect(svg.fit, BoxFit.cover);
      expect(svg.width, 20);
      expect(_bareBox, findsNothing);
    });
  });

  group('a bare logo', () {
    final Color mixed = Color.lerp(_ground, _tint, .26)!;

    test('its ground is the project color 26 % into #10141D', () {
      expect(projectBareColor(_bare), mixed);
      // Without a tint, its mono.
      expect(projectBareColor(const ProjectLook(mono: _mono, full: false)), Color.lerp(_ground, _mono, .26));
      // A logo in dark ink sits on a light square.
      expect(projectBareColor(const ProjectLook(mono: _mono, full: false, dark: true)), Color.lerp(const Color(0xFFEEF1F6), _mono, .10));
      expect(ProjectLook.tryParse(<String, Object?>{'k': 'a', 'full': false, 'dark': true})!.dark, isTrue);
      expect(ProjectLook.tryParse(<String, Object?>{'k': 'a'})!.dark, isFalse);
    });

    testWidgets('a PNG sits centred at 78 % on the mixed color', (WidgetTester tester) async {
      await tester.pumpWidget(_host(ProjectBadge(size: 32, look: _bare, image: ProjectImage.fromDataUrl(_png))));
      expect(_bareBox, findsOneWidget);
      final Container box = tester.widget(_bareBox);
      expect(box.color, mixed);
      expect(tester.getSize(_bareBox), const Size(32, 32));
      expect(tester.widget<ClipRRect>(_img).borderRadius, BorderRadius.circular(10));
      final Finder pic = find.descendant(of: _bareBox, matching: find.byType(Image));
      final Image image = tester.widget(pic);
      expect(image.fit, BoxFit.contain);
      expect(tester.getSize(pic), const Size(32 * .78, 32 * .78));
      expect(tester.getCenter(pic), tester.getCenter(_bareBox));
    });

    testWidgets('an SVG too, at 78 % with contain', (WidgetTester tester) async {
      await tester.pumpWidget(_host(ProjectBadge(size: 20, look: _bare, image: ProjectImage.fromDataUrl(_svg))));
      final SvgPicture svg = tester.widget(find.descendant(of: _bareBox, matching: find.byType(SvgPicture)));
      expect(svg.fit, BoxFit.contain);
      expect(svg.width, 20 * .78);
      expect((tester.widget<Container>(_bareBox)).color, mixed);
    });

    testWidgets('without an image, the letters as before', (WidgetTester tester) async {
      await tester.pumpWidget(_host(const ProjectBadge(size: 32, look: _bare)));
      expect(_bareBox, findsNothing);
      final Container letters = tester.widget(find.byKey(const ValueKey<String>('proj-letters')));
      expect((letters.decoration! as BoxDecoration).color, _mono);
      expect(find.text('ME'), findsOneWidget);
    });

    testWidgets('«En sombra» still dims it when calm', (WidgetTester tester) async {
      await tester.pumpWidget(_host(ProjectBadge(size: 32, look: _bare, image: ProjectImage.fromDataUrl(_png))));
      final ColorFiltered calm = tester.widget(find.byKey(const ValueKey<String>('proj-calm')));
      expect(calm.colorFilter, calmProjectFilter);
      expect(find.descendant(of: find.byKey(const ValueKey<String>('proj-calm')), matching: _bareBox), findsOneWidget);
    });
  });
}

extension on ProjectLook {
  /// The same look without an icon file (its letters show).
  ProjectLook copyWithoutKey() =>
      ProjectLook(project: project, letters: letters, mono: mono, tint: tint, full: full);
}
