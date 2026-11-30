import 'package:flutter_test/flutter_test.dart';
import 'package:phone_receiver/main.dart';

void main() {
  testWidgets('SpeakerReceiverApp loads smoke test', (WidgetTester tester) async {
    await tester.pumpWidget(const SpeakerReceiverApp());

    expect(find.text('Phone Speaker Receiver'), findsOneWidget);
    expect(find.text('Scan PC Offer QR'), findsOneWidget);
  });
}