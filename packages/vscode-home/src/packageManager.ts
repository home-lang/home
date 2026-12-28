import { spawn } from 'child_process';
import * as fs from 'fs';
import * as https from 'https';
import * as path from 'path';
import * as vscode from 'vscode';

interface PackageInfo {
    name: string;
    version: string;
    description: string;
    author?: string;
    license?: string;
    homepage?: string;
}

interface SearchResponse {
    packages?: PackageInfo[];
}

const HTTP_TIMEOUT_MS = 15_000;

function errMessage(error: unknown): string {
    return error instanceof Error ? error.message : String(error);
}

export class HomePackageManager {
    private readonly REGISTRY_URL = 'https://registry.home-lang.org';
    private readonly _outputChannel: vscode.OutputChannel;

    constructor() {
        this._outputChannel = vscode.window.createOutputChannel('Home Package Manager');
    }

    public async searchPackages(): Promise<void> {
        const searchTerm = await vscode.window.showInputBox({
            prompt: 'Search for Home packages',
            placeHolder: 'Enter package name or keywords'
        });

        if (!searchTerm) {
            return;
        }

        this._outputChannel.clear();
        this._outputChannel.appendLine(`Searching for: ${searchTerm}`);
        this._outputChannel.show();

        try {
            const results = await this.fetchPackages(searchTerm);

            if (results.length === 0) {
                vscode.window.showInformationMessage('No packages found');
                return;
            }

            // Show results in quick pick
            const quickPickItems = results.map(pkg => ({
                label: pkg.name,
                description: pkg.version,
                detail: pkg.description,
                package: pkg
            }));

            const selected = await vscode.window.showQuickPick(quickPickItems, {
                placeHolder: 'Select a package to install'
            });

            if (selected) {
                await this.installPackage(selected.package.name, selected.package.version);
            }

        } catch (error) {
            const msg = errMessage(error);
            this._outputChannel.appendLine(`Error searching packages: ${msg}`);
            vscode.window.showErrorMessage(`Failed to search packages: ${msg}`);
        }
    }

    public async installPackage(packageName?: string, version?: string): Promise<void> {
        let pkgName = packageName;
        let pkgVersion = version;

        if (!pkgName) {
            pkgName = await vscode.window.showInputBox({
                prompt: 'Enter package name',
                placeHolder: 'package-name'
            });

            if (!pkgName) {
                return;
            }
        }

        if (!pkgVersion) {
            pkgVersion = await vscode.window.showInputBox({
                prompt: 'Enter package version (or leave empty for latest)',
                placeHolder: 'latest'
            });
        }

        const workspaceFolder = vscode.workspace.workspaceFolders?.[0];
        if (!workspaceFolder) {
            vscode.window.showErrorMessage('No workspace folder open');
            return;
        }

        if (!/^(@[a-z0-9-~][a-z0-9-._~]*\/)?[a-z0-9-~][a-z0-9-._~]*$/i.test(pkgName)) {
            vscode.window.showErrorMessage(`Invalid package name: ${pkgName}`);
            return;
        }
        if (pkgVersion && pkgVersion !== 'latest' && !/^[0-9A-Za-z.+-]+$/.test(pkgVersion)) {
            vscode.window.showErrorMessage(`Invalid package version: ${pkgVersion}`);
            return;
        }

        this._outputChannel.clear();
        this._outputChannel.appendLine(`Installing ${pkgName}${pkgVersion ? `@${pkgVersion}` : ''}...`);
        this._outputChannel.show();

        const config = vscode.workspace.getConfiguration('home');
        const ionPath = config.get<string>('path') || 'home';

        const installArgs = ['package', 'install'];
        if (pkgVersion && pkgVersion !== 'latest') {
            installArgs.push(`--version=${pkgVersion}`);
        }
        installArgs.push('--', pkgName);

        return new Promise((resolve, reject) => {
            const child = spawn(ionPath, installArgs, {
                cwd: workspaceFolder.uri.fsPath
            });

            child.stdout?.on('data', (data: Buffer) => {
                this._outputChannel.appendLine(data.toString());
            });

            child.stderr?.on('data', (data: Buffer) => {
                this._outputChannel.appendLine(`[ERROR] ${data.toString()}`);
            });

            child.on('error', (error) => {
                this._outputChannel.appendLine(`[ERROR] Failed to launch '${ionPath}': ${error.message}`);
                vscode.window.showErrorMessage(`Failed to install ${pkgName}: ${error.message}`);
                reject(error);
            });

            child.on('exit', (code) => {
                if (code === 0) {
                    this._outputChannel.appendLine(`Successfully installed ${pkgName}`);
                    vscode.window.showInformationMessage(`Package ${pkgName} installed successfully`);
                    resolve();
                } else {
                    this._outputChannel.appendLine(`Installation failed with code ${code}`);
                    vscode.window.showErrorMessage(`Failed to install ${pkgName}`);
                    reject(new Error(`Installation failed with code ${code}`));
                }
            });
        });
    }

    public async publishPackage(): Promise<void> {
        const workspaceFolder = vscode.workspace.workspaceFolders?.[0];
        if (!workspaceFolder) {
            vscode.window.showErrorMessage('No workspace folder open');
            return;
        }

        // Check if package.home exists
        const packageFilePath = path.join(workspaceFolder.uri.fsPath, 'package.home');
        if (!fs.existsSync(packageFilePath)) {
            vscode.window.showErrorMessage('No package.home file found in workspace');
            return;
        }

        const confirm = await vscode.window.showWarningMessage(
            'Publish package to Home registry?',
            'Publish',
            'Cancel'
        );

        if (confirm !== 'Publish') {
            return;
        }

        this._outputChannel.clear();
        this._outputChannel.appendLine('Publishing package...');
        this._outputChannel.show();

        const config = vscode.workspace.getConfiguration('home');
        const ionPath = config.get<string>('path') || 'home';

        return new Promise((resolve, reject) => {
            const child = spawn(ionPath, ['package', 'publish'], {
                cwd: workspaceFolder.uri.fsPath
            });

            child.stdout?.on('data', (data: Buffer) => {
                this._outputChannel.appendLine(data.toString());
            });

            child.stderr?.on('data', (data: Buffer) => {
                this._outputChannel.appendLine(`[ERROR] ${data.toString()}`);
            });

            child.on('error', (error) => {
                this._outputChannel.appendLine(`[ERROR] Failed to launch '${ionPath}': ${error.message}`);
                vscode.window.showErrorMessage(`Failed to publish package: ${error.message}`);
                reject(error);
            });

            child.on('exit', (code) => {
                if (code === 0) {
                    this._outputChannel.appendLine('Package published successfully');
                    vscode.window.showInformationMessage('Package published successfully');
                    resolve();
                } else {
                    this._outputChannel.appendLine(`Publishing failed with code ${code}`);
                    vscode.window.showErrorMessage('Failed to publish package');
                    reject(new Error(`Publishing failed with code ${code}`));
                }
            });
        });
    }

    public async updatePackages(): Promise<void> {
        const workspaceFolder = vscode.workspace.workspaceFolders?.[0];
        if (!workspaceFolder) {
            vscode.window.showErrorMessage('No workspace folder open');
            return;
        }

        this._outputChannel.clear();
        this._outputChannel.appendLine('Updating packages...');
        this._outputChannel.show();

        const config = vscode.workspace.getConfiguration('home');
        const ionPath = config.get<string>('path') || 'home';

        return new Promise((resolve, reject) => {
            const child = spawn(ionPath, ['package', 'update'], {
                cwd: workspaceFolder.uri.fsPath
            });

            child.stdout?.on('data', (data: Buffer) => {
                this._outputChannel.appendLine(data.toString());
            });

            child.stderr?.on('data', (data: Buffer) => {
                this._outputChannel.appendLine(`[ERROR] ${data.toString()}`);
            });

            child.on('error', (error) => {
                this._outputChannel.appendLine(`[ERROR] Failed to launch '${ionPath}': ${error.message}`);
                vscode.window.showErrorMessage(`Failed to update packages: ${error.message}`);
                reject(error);
            });

            child.on('exit', (code) => {
                if (code === 0) {
                    this._outputChannel.appendLine('Packages updated successfully');
                    vscode.window.showInformationMessage('Packages updated successfully');
                    resolve();
                } else {
                    this._outputChannel.appendLine(`Update failed with code ${code}`);
                    vscode.window.showErrorMessage('Failed to update packages');
                    reject(new Error(`Update failed with code ${code}`));
                }
            });
        });
    }

    private async fetchPackages(query: string, redirectsRemaining = 5, targetUrl?: string): Promise<PackageInfo[]> {
        const MAX_RESPONSE_BYTES = 4 * 1024 * 1024;
        const url = targetUrl ?? `${this.REGISTRY_URL}/search?q=${encodeURIComponent(query)}`;
        return new Promise((resolve, reject) => {
            const options: https.RequestOptions = {
                headers: { 'User-Agent': 'home-vscode-extension' },
                timeout: HTTP_TIMEOUT_MS,
            };

            const req = https.get(url, options, (res) => {
                const status = res.statusCode ?? 0;
                if (status >= 300 && status < 400 && res.headers.location) {
                    res.resume();
                    if (redirectsRemaining <= 0) {
                        reject(new Error('Too many redirects from registry'));
                        return;
                    }
                    const nextUrl = new URL(res.headers.location, url).toString();
                    if (!nextUrl.startsWith('https://')) {
                        reject(new Error('Refusing non-HTTPS redirect from registry'));
                        return;
                    }
                    this.fetchPackages(query, redirectsRemaining - 1, nextUrl).then(resolve, reject);
                    return;
                }
                if (status >= 400) {
                    res.resume();
                    reject(new Error(`Registry responded with HTTP ${status}`));
                    return;
                }

                const chunks: Buffer[] = [];
                let totalBytes = 0;
                res.on('data', (chunk: Buffer) => {
                    totalBytes += chunk.length;
                    if (totalBytes > MAX_RESPONSE_BYTES) {
                        req.destroy(new Error('Registry response exceeded size limit'));
                        return;
                    }
                    chunks.push(chunk);
                });
                res.on('end', () => {
                    try {
                        const result = JSON.parse(Buffer.concat(chunks).toString('utf-8')) as SearchResponse;
                        resolve(result.packages ?? []);
                    } catch (error) {
                        reject(error);
                    }
                });
            });

            req.on('timeout', () => {
                req.destroy(new Error(`Registry request timed out after ${HTTP_TIMEOUT_MS}ms`));
            });
            req.on('error', reject);
        });
    }

    public dispose(): void {
        this._outputChannel.dispose();
    }
}
