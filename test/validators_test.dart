import 'package:flutter_test/flutter_test.dart';
import 'package:audit_management_app_frontend/core/utils/validators.dart';

void main() {
  test('an address is taken by its shape, as the server does', () {
    for (final ok in [
      'asha@vistarlogitek.com',
      ' asha.rao@mail.vistarlogitek.co.in ',
      'asha+audit@example.com',
      "d'souza@example.com",
      'uat+0123456789abcdef0123456789abcdef@vistar.test',
    ]) {
      expect(Validators.validateEmail(ok), isNull, reason: ok);
    }
    for (final wrong in ['asha', 'asha@', '@example.com', 'asha@example', 'asha@example.', 'asha rao@example.com', 'a@b@example.com']) {
      expect(Validators.validateEmail(wrong), 'Enter a valid email address', reason: wrong);
    }
    expect(Validators.validateEmail('  '), 'Email address is required');
  });
}
