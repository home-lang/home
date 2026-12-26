import * as core from '@actions/core';
import * as exec from '@actions/exec';
import * as tc from '@actions/tool-cache';
import * as crypto from 'crypto';
import * as fs from 'fs';
import * as https from 'https';
import * as os from 'os';
import * as path from 'path';

const GITHUB_REPO = 'home-lang/home';
const INSTALL_BASE = `https://github.com/${GITHUB_REPO}/releases/download`;
const HTTP_TIMEOUT_MS = 30_000;
const MAX_JSON_BYTES = 10 * 1024 * 1024;

type Platform = 'darwin' | 'linux' | 'windows';
type Arch = 'x64' | 'arm64';

interface GitHubRelease {
  tag_name?: string;
  prerelease?: boolean;
}

async function run(): Promise<void> {
  try {
    let version = core.getInput('home-version') || 'latest';
    const versionFile = core.getInput('home-version-file');

    if (versionFile) {
      if (!fs.existsSync(versionFile)) {
        throw new Error(`Specified home-version-file does not exist: ${versionFile}`);
      }
      const fileVersion = fs.readFileSync(versionFile, 'utf-8').trim();
      if (!fileVersion) {
        throw new Error(`Specified home-version-file is empty: ${versionFile}`);
      }
      version = fileVersion;
    }

    const enableCache = core.getInput('cache') === 'true';

    core.info(`Setting up Home ${version}...`);

    let homePath: string | undefined;

    if (enableCache && version !== 'latest' && version !== 'canary') {
      const normalized = version.replace(/^v/, '');
      homePath = tc.find('home', normalized);
      if (homePath) {
        core.info(`Found Home ${normalized} in cache`);
        core.addPath(homePath);
        await verifyInstallation();
        core.setOutput('home-version', normalized);
        core.setOutput('home-path', homePath);
        return;
      }
    }

    const actualVersion = await resolveVersion(version);
    core.info(`Resolved version: ${actualVersion}`);

    if (enableCache) {
      homePath = tc.find('home', actualVersion);
      if (homePath) {
        core.info(`Found Home ${actualVersion} in cache`);
        core.addPath(homePath);
        await verifyInstallation();
        core.setOutput('home-version', actualVersion);
        core.setOutput('home-path', homePath);
        return;
      }
    }

    const url = getDownloadUrl(actualVersion);
    core.info(`Downloading Home from ${url}`);

    const downloadPath = await tc.downloadTool(url);
    const expectedSha = core.getInput('sha256').trim() || await fetchReleaseSha256(actualVersion, path.basename(url));
    verifySha256(downloadPath, expectedSha);
    core.info('SHA256 checksum verified. Extracting Home...');

    let extractedPath: string;
    if (url.endsWith('.tar.gz')) {
      extractedPath = await tc.extractTar(downloadPath);
    } else if (url.endsWith('.zip')) {
      extractedPath = await tc.extractZip(downloadPath);
    } else {
      throw new Error(`Unsupported archive format: ${url}`);
    }

    homePath = enableCache
      ? await tc.cacheDir(extractedPath, 'home', actualVersion)
      : extractedPath;

    core.addPath(homePath);

    await verifyInstallation();

    core.info(`Home ${actualVersion} installed successfully`);
    core.setOutput('home-version', actualVersion);
    core.setOutput('home-path', homePath);
  } catch (error) {
    core.setFailed(error instanceof Error ? error.message : String(error));
  }
}

async function resolveVersion(version: string): Promise<string> {
  if (version !== 'latest' && version !== 'canary') {
    return version.replace(/^v/, '');
  }

  const apiUrl = version === 'latest'
    ? `https://api.github.com/repos/${GITHUB_REPO}/releases/latest`
    : `https://api.github.com/repos/${GITHUB_REPO}/releases`;

  const data = await fetchJson<GitHubRelease | GitHubRelease[]>(apiUrl);

  if (version === 'latest') {
    const tagName = !Array.isArray(data) ? data?.tag_name : undefined;
    if (!tagName) {
      throw new Error(`No releases found for ${GITHUB_REPO}. Please publish a release first.`);
    }
    return tagName.replace(/^v/, '');
  }

  if (Array.isArray(data)) {
    const prerelease = data.find((r) => r.prerelease);
    if (prerelease?.tag_name) {
      return prerelease.tag_name.replace(/^v/, '');
    }
  }

  throw new Error(`No canary/prerelease found for ${GITHUB_REPO}`);
}

function fetchJson<T>(url: string): Promise<T | null> {
  return new Promise((resolve, reject) => {
    const headers: Record<string, string> = {
      'User-Agent': 'setup-home-action',
      Accept: 'application/vnd.github.v3+json',
    };

    const token = process.env.GITHUB_TOKEN;
    if (token) {
      headers.Authorization = `token ${token}`;
    }

    const req = https.get(url, { headers, timeout: HTTP_TIMEOUT_MS }, (res) => {
      if (res.statusCode === 404) {
        res.resume();
        resolve(null);
        return;
      }

      if (res.statusCode !== 200) {
        res.resume();
        reject(new Error(`GitHub API returned HTTP ${res.statusCode} for ${url}`));
        return;
      }

      const chunks: Buffer[] = [];
      let totalBytes = 0;
      res.on('data', (chunk: Buffer) => {
        totalBytes += chunk.length;
        if (totalBytes > MAX_JSON_BYTES) {
          req.destroy(new Error(`GitHub API response exceeded ${MAX_JSON_BYTES} bytes for ${url}`));
          return;
        }
        chunks.push(chunk);
      });
      res.on('end', () => {
        try {
          resolve(JSON.parse(Buffer.concat(chunks).toString('utf-8')) as T);
        } catch {
          reject(new Error(`Failed to parse GitHub API response from ${url}`));
        }
      });
    });

    req.on('timeout', () => {
      req.destroy(new Error(`Request to ${url} timed out after ${HTTP_TIMEOUT_MS}ms`));
    });
    req.on('error', reject);
  });
}

async function fetchReleaseSha256(version: string, archiveName: string): Promise<string> {
  const normalizedVersion = version.replace(/^v/, '');
  const checksumUrls = [
    `${INSTALL_BASE}/v${normalizedVersion}/${archiveName}.sha256`,
    `${INSTALL_BASE}/v${normalizedVersion}/SHA256SUMS`,
  ];

  for (const checksumUrl of checksumUrls) {
    try {
      const checksumFile = await tc.downloadTool(checksumUrl);
      const content = fs.readFileSync(checksumFile, 'utf-8');
      for (const rawLine of content.split(/\r?\n/)) {
        const line = rawLine.trim();
        if (!line) continue;
        const match = line.match(/^([0-9a-fA-F]{64})(?:\s+\*?(.+))?$/);
        if (!match) continue;
        const [, digest, filename] = match;
        if (!filename || path.basename(filename.trim()) === archiveName) {
          return digest.toLowerCase();
        }
      }
    } catch {
      // Try next checksum manifest location
    }
  }

  throw new Error(
    `Unable to locate SHA256 checksum for ${archiveName} (v${normalizedVersion}). Provide the sha256 input or publish SHA256SUMS with the release.`
  );
}

export function verifySha256(filePath: string, expectedHex: string): void {
  const normalized = expectedHex.trim().toLowerCase();
  if (!/^[0-9a-f]{64}$/.test(normalized)) {
    throw new Error(`Invalid SHA256 checksum format: ${expectedHex}`);
  }
  const actual = crypto.createHash('sha256').update(fs.readFileSync(filePath)).digest('hex');
  const expectedBuf = Buffer.from(normalized, 'hex');
  const actualBuf = Buffer.from(actual, 'hex');
  if (!crypto.timingSafeEqual(expectedBuf, actualBuf)) {
    throw new Error(`SHA256 mismatch for ${filePath}: expected ${normalized}, got ${actual}`);
  }
}

export function getDownloadUrl(
  version: string,
  platform: Platform = getPlatform(),
  arch: Arch = getArch(),
): string {
  const ext = platform === 'windows' ? 'zip' : 'tar.gz';
  const normalizedVersion = version.replace(/^v/, '');
  if (!/^[0-9A-Za-z._+-]+$/.test(normalizedVersion) || normalizedVersion.includes('..')) {
    throw new Error(`Invalid Home version string: ${version}`);
  }
  return `${INSTALL_BASE}/v${normalizedVersion}/home-${platform}-${arch}.${ext}`;
}

export function getPlatform(platform: NodeJS.Platform = os.platform()): Platform {
  switch (platform) {
    case 'darwin': return 'darwin';
    case 'linux': return 'linux';
    case 'win32': return 'windows';
    default: throw new Error(`Unsupported platform: ${platform}`);
  }
}

export function getArch(arch: string = os.arch()): Arch {
  switch (arch) {
    case 'x64': return 'x64';
    case 'arm64': return 'arm64';
    default: throw new Error(`Unsupported architecture: ${arch}`);
  }
}

async function verifyInstallation(): Promise<void> {
  try {
    await exec.exec('home', ['--version']);
  } catch {
    throw new Error('Home installation verification failed');
  }
}

if (process.env.NODE_ENV !== 'test' && !process.env.BUN_TEST) {
  run();
}
