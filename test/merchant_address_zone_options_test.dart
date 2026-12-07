import 'package:ell_tall_market/widgets/address/address_form_section.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('store dropdowns only offer configured delivery zones', (
    tester,
  ) async {
    final governorate = TextEditingController(text: 'محافظة قديمة');
    final city = TextEditingController(text: 'مدينة قديمة');
    final area = TextEditingController(text: 'منطقة قديمة');
    final street = TextEditingController(text: 'اسم الشارع');
    final landmark = TextEditingController();
    final governorateFocus = FocusNode();
    final cityFocus = FocusNode();
    final streetFocus = FocusNode();
    addTearDown(() {
      for (final controller in [governorate, city, area, street, landmark]) {
        controller.dispose();
      }
      for (final focus in [governorateFocus, cityFocus, streetFocus]) {
        focus.dispose();
      }
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: AddressFormSection(
              formKey: GlobalKey<FormState>(),
              governorateController: governorate,
              cityController: city,
              areaController: area,
              streetController: street,
              landmarkController: landmark,
              governorateFocus: governorateFocus,
              cityFocus: cityFocus,
              streetFocus: streetFocus,
              onPickFromMap: () {},
              showMapPicker: false,
              governorateOptions: const ['الإسماعيلية'],
              cityOptions: const ['التل الكبير'],
              areaOptions: const ['المحطة'],
              allowUnlistedZoneValues: false,
            ),
          ),
        ),
      ),
    );

    final dropdowns = find.byType(DropdownButton<String>);
    final fields = tester
        .widgetList<DropdownButton<String>>(dropdowns)
        .toList();
    expect(fields.map((field) => field.value), [null, null, null]);
    expect(fields[0].items!.map((item) => item.value), ['الإسماعيلية']);
    expect(fields[1].items!.map((item) => item.value), ['التل الكبير']);
    expect(fields[2].items!.map((item) => item.value), ['', 'المحطة']);
    expect(governorate.text, 'محافظة قديمة');

    await tester.ensureVisible(dropdowns.last);
    await tester.tap(dropdowns.last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('بدون منطقة محددة').last);
    await tester.pumpAndSettle();
    expect(area.text, isEmpty);
  });
}
