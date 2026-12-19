// Anchor tests to the package root: relative paths resolve against the
// process cwd, so IDE or nested-directory launches fail with bogus
// "file not found" reds; walk up from Directory.current to pubspec.yaml.
import 'dart:io';

/// The package root (nearest ancestor containing pubspec.yaml); returns the
/// current directory when none is found, letting the caller's read fail
/// naturally.
Directory packageRoot() {
  var root = Directory.current;
  while (!File.fromUri(root.uri.resolve('pubspec.yaml')).existsSync() &&
      root.parent.path != root.path) {
    root = root.parent;
  }
  return root;
}
