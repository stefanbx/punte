// The invite text and the feedback link: what they carry, and what they must never carry.
//
//   cd app && flutter test test/growth_links_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:punte/growth.dart';

void main() {
  test('the invite always carries the public download link', () {
    expect(inviteText(), contains(kDownloadUrl));
    expect(inviteText(handle: 'mira'), contains(kDownloadUrl));
  });

  test('the invite names a chosen handle, but not the shared default one', () {
    expect(inviteText(handle: 'mira'), contains('@mira'));
    expect(inviteText(handle: '  mira '), contains('@mira\n'));
    expect(inviteText(handle: kDefaultHandle), isNot(contains('@')));
    expect(inviteText(), isNot(contains('@')));
  });

  test('the feedback link opens a new issue on the public repo with the app facts', () {
    final u = Uri.parse(feedbackIssueUrl(version: '2.5.16', platform: 'android'));
    expect(u.scheme, 'https');
    expect(u.host, 'github.com');
    expect(u.path, '/stefanbx/punte/issues/new');
    expect(u.queryParameters['title'], 'Feedback: ');
    expect(u.queryParameters['body'], contains('App version: 2.5.16'));
    expect(u.queryParameters['body'], contains('Platform: android'));
  });

  test('the feedback link carries only the two facts it is given', () {
    final u = Uri.parse(feedbackIssueUrl(version: '1', platform: 'ios'));
    expect(u.queryParameters.keys.toSet(), {'title', 'body'});
    expect(u.toString(), isNot(contains('nano_')));
  });
}
