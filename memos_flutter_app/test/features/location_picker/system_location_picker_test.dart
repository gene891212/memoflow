import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/location/device_location_service.dart';
import 'package:memos_flutter_app/data/location/models/canonical_coordinate.dart';
import 'package:memos_flutter_app/data/location/providers/system_location_provider_adapter.dart';
import 'package:memos_flutter_app/data/models/location_settings.dart';
import 'package:memos_flutter_app/data/models/memo_location.dart';
import 'package:memos_flutter_app/features/location_picker/system_location_picker.dart';
import 'package:memos_flutter_app/i18n/strings.g.dart';
import 'package:geocoding/geocoding.dart';

void main() {
  const here = CanonicalCoordinate(latitude: 25.033, longitude: 121.565);
  final settings = LocationSettings.defaults.copyWith(enabled: true);

  SystemLocationPickerController buildController({
    List<Placemark> placemarks = const [
      Placemark(administrativeArea: '台北市', locality: '台北市'),
    ],
    Future<CanonicalCoordinate> Function()? read,
    MemoLocation? initialLocation,
  }) {
    return SystemLocationPickerController(
      adapter: SystemLocationProviderAdapter(
        lookup: (_, _) async => placemarks,
      ),
      settings: settings,
      initialLocation: initialLocation,
      readCurrentCoordinate: read ?? () async => here,
    );
  }

  test('locate fills the coordinate and the looked-up name', () async {
    final controller = buildController();
    expect(controller.canConfirm, isFalse);

    await controller.locate();

    expect(controller.coordinate, here);
    expect(controller.suggestedName, '台北市');
    expect(controller.addressMissing, isFalse);
    final result = controller.confirm('  我的咖啡店 ');
    expect(result?.placeholder, '我的咖啡店');
    expect(result?.latitude, here.latitude);
    controller.dispose();
  });

  test('locate flags a missing address but keeps the coordinate', () async {
    final controller = buildController(placemarks: const []);

    await controller.locate();

    expect(controller.coordinate, here);
    expect(controller.addressMissing, isTrue);
    expect(controller.canConfirm, isTrue);
    controller.dispose();
  });

  test('locate reports the device error code', () async {
    final controller = buildController(
      read: () async => throw LocationException('permission_denied'),
    );

    await controller.locate();

    expect(controller.coordinate, isNull);
    expect(controller.errorMessage, 'permission_denied');
    expect(controller.canConfirm, isFalse);
    controller.dispose();
  });

  testWidgets('panel shows the looked-up name and returns the edited one', (
    tester,
  ) async {
    LocaleSettings.setLocale(AppLocale.en);
    final controller = buildController(
      initialLocation: const MemoLocation(
        placeholder: 'Old place',
        latitude: 1,
        longitude: 2,
      ),
    );
    MemoLocation? popped;

    await tester.pumpWidget(
      TranslationProvider(
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  popped = await showDialog<MemoLocation>(
                    context: context,
                    builder: (_) => Dialog(
                      child: SystemLocationPickerPanel(controller: controller),
                    ),
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.widgetWithText(TextField, 'Old place'), findsOneWidget);

    await tester.tap(find.text('Locate again'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, '台北市'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'Office');
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();

    expect(popped?.placeholder, 'Office');
    expect(popped?.latitude, here.latitude);
    controller.dispose();
  });
}
