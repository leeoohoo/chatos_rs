const platforms = [
  ['macos-arm64', 'Apple 芯片'],
  ['macos-x64', 'Intel 芯片'],
] as const;

export function macDownloads(payload: unknown) {
  const catalog = payload as { available?: boolean, release?: { version?: string, artifacts?: unknown[] } } | null;
  const release = catalog?.release;
  if (catalog?.available !== true || typeof release?.version !== 'string' || !release.version.trim() ||
      !Array.isArray(release.artifacts)) return [];
  const { version, artifacts } = release;
  return platforms.flatMap(([platform, label]) => {
    const url = '/api/site/downloads/' + platform;
    const available = artifacts.some(item => {
      const file = item as { platform?: string, download_url?: string } | null;
      return file?.platform === platform && file.download_url === url;
    });
    return available ? [{ label, url, version }] : [];
  });
}
