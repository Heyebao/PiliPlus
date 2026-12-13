abstract final class BuildConfig {
  static const int versionCode = int.fromEnvironment(
    'pili.code',
    defaultValue: 1,
  );
  static const String versionName = String.fromEnvironment(
    'pili.name',
    defaultValue: 'SNAPSHOT',
  );

  static const int buildTime = int.fromEnvironment('pili.time');
  static const String commitHash = String.fromEnvironment(
    'pili.hash',
    defaultValue: 'N/A',
  );

  static const bool isDev = bool.fromEnvironment('pili.dev');
  static const String repoUrl = String.fromEnvironment(
    'pili.repo',
    defaultValue: 'https://github.com/Heyebao/PiliPlus',
  );
  static const String releaseApiUrl = String.fromEnvironment(
    'pili.release_api',
    defaultValue: 'https://api.github.com/repos/Heyebao/PiliPlus/releases',
  );
}
