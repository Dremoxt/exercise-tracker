import 'package:exercise_tracker/main.dart';
import 'package:exercise_tracker/providers/exercise_provider.dart';
import 'package:exercise_tracker/services/database_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  testWidgets('tabs wait for the database to open at launch', (tester) async {
    // Not initialized yet: the state every tab is in on the first frame.
    await tester.pumpWidget(ChangeNotifierProvider(
      create: (_) => ExerciseProvider(DatabaseService()),
      child: const MaterialApp(home: MainNavigationScreen()),
    ));

    expect(tester.takeException(), isNull);
  });
}
