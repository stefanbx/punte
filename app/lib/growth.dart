// Growth helpers: the text of an invite and the address of a feedback report.
//
// Both are plain functions so a test can pin their output without a phone. The menu in main.dart
// only hands their result to the OS share sheet (invite) or to the system browser (feedback).

/// The public, self-hosted download page. The node serves it itself (`/`, `/download`, `/get`), so
/// the network hosts its own installer — never a Claude artifact URL, which is private to its owner.
const String kDownloadUrl = 'https://xchat-alpha-node.fly.dev/download';

/// The public repo whose issue tracker takes alpha feedback.
const String kFeedbackRepo = 'https://github.com/stefanbx/punte';

/// The handle a new account gets before its owner picks one. It names nobody, so an invite leaves it out.
const String kDefaultHandle = 'you.xno';

/// The message a user shares to invite a friend. It names the user's handle only when the user chose
/// one, so the friend can find and follow them after the install.
String inviteText({String handle = ''}) {
  final h = handle.trim();
  final followLine = (h.isEmpty || h == kDefaultHandle) ? '' : '\nFollow me there: @$h';
  return 'Join me on Punte: a social app with no company behind it, where a post can earn '
      'feeless XNO tips.$followLine\n\nGet the app: $kDownloadUrl';
}

/// A link that opens a new issue on the feedback repo with the title and the app facts filled in.
/// It carries ONLY the app version and the platform name — never the account, the handle or a key,
/// because a URL ends up in browser history and server logs.
String feedbackIssueUrl({required String version, required String platform}) {
  final body = 'What happened:\n\n\nWhat I expected:\n\n\n---\n'
      'App version: $version\nPlatform: $platform\n';
  return Uri.parse('$kFeedbackRepo/issues/new').replace(queryParameters: {
    'title': 'Feedback: ',
    'body': body,
  }).toString();
}
