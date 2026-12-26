import { ChildProcess, spawn } from 'child_process';
import * as fs from 'fs/promises';
import * as path from 'path';
import * as vscode from 'vscode';

interface ProfileData {
    type: 'function_call' | string;
    name: string;
    duration: number;
    timestamp: number;
}

interface FunctionStats {
    name: string;
    callCount: number;
    totalTime: number;
    minTime: number;
    maxTime: number;
    avgTime: number;
}

interface ProfileSummary {
    totalTime: number;
    functionCount: number;
    topFunctions: FunctionStats[];
}

interface ProfileReport {
    timestamp: string;
    summary: ProfileSummary;
    data: ProfileData[];
}

function escapeHtml(value: unknown): string {
    return String(value)
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;')
        .replace(/'/g, '&#39;');
}

export class HomeProfiler {
    private _isRunning = false;
    private _process: ChildProcess | undefined;
    private readonly _outputChannel: vscode.OutputChannel;
    private readonly _statusBarItem: vscode.StatusBarItem;
    private _profileData: ProfileData[] = [];

    constructor() {
        this._outputChannel = vscode.window.createOutputChannel('Home Profiler');
        this._statusBarItem = vscode.window.createStatusBarItem(
            vscode.StatusBarAlignment.Right,
            100
        );
        this._statusBarItem.text = '$(pulse) Home Profiler';
        this._statusBarItem.command = 'home.profiler.viewReport';
    }

    public async start(program?: string): Promise<void> {
        if (this._isRunning) {
            vscode.window.showWarningMessage('Profiler is already running');
            return;
        }

        const editor = vscode.window.activeTextEditor;
        const filePath = program || editor?.document.uri.fsPath;

        if (!filePath) {
            vscode.window.showErrorMessage('No Home file to profile');
            return;
        }

        const config = vscode.workspace.getConfiguration('home');
        const ionPath = config.get<string>('path') || 'home';

        this._isRunning = true;
        this._profileData = [];
        this._statusBarItem.text = "$(pulse) Profiling...";
        this._statusBarItem.show();

        this._outputChannel.clear();
        this._outputChannel.appendLine(`Starting profiler for ${filePath}`);
        this._outputChannel.show();

        try {
            this._process = spawn(ionPath, ['profile', filePath], {
                cwd: path.dirname(filePath)
            });

            this._process.stdout?.on('data', (data) => {
                this.processOutput(data.toString());
            });

            this._process.stderr?.on('data', (data) => {
                this._outputChannel.appendLine(`[ERROR] ${data.toString()}`);
            });

            this._process.on('error', (err) => {
                this._outputChannel.appendLine(`Profiler process error: ${err.message}`);
                this.stop();
                vscode.window.showErrorMessage(`Failed to run profiler: ${err.message}`);
            });

            this._process.on('exit', async (code) => {
                this._outputChannel.appendLine(`Profiler exited with code ${code}`);
                this.stop();
                if (code === 0) {
                    await this.saveReport();
                    const selection = await vscode.window.showInformationMessage(
                        'Profiling complete. View report?',
                        'View Report'
                    );
                    if (selection === 'View Report') {
                        await this.viewReport();
                    }
                }
            });

        } catch (error) {
            this._outputChannel.appendLine(`Failed to start profiler: ${error}`);
            this.stop();
            vscode.window.showErrorMessage(`Failed to start profiler: ${error}`);
        }
    }

    public stop(): void {
        if (this._process) {
            this._process.kill();
            this._process = undefined;
        }

        this._isRunning = false;
        this._statusBarItem.text = "$(pulse) Home Profiler";
        this._statusBarItem.hide();
    }

    public isRunning(): boolean {
        return this._isRunning;
    }

    private static readonly PROFILE_PREFIX = '[PROFILE]';

    private processOutput(data: string): void {
        const lines = data.split('\n');

        for (const line of lines) {
            this._outputChannel.appendLine(line);

            if (line.startsWith(HomeProfiler.PROFILE_PREFIX)) {
                try {
                    const jsonData = line.slice(HomeProfiler.PROFILE_PREFIX.length).trim();
                    const profileEntry = JSON.parse(jsonData) as ProfileData;
                    this._profileData.push(profileEntry);
                } catch (e) {
                    this._outputChannel.appendLine(`Failed to parse profile data: ${e}`);
                }
            }
        }
    }

    private async saveReport(): Promise<void> {
        if (this._profileData.length === 0) {
            this._outputChannel.appendLine('No profiler data collected');
            return;
        }

        const workspaceFolder = vscode.workspace.workspaceFolders?.[0];
        if (!workspaceFolder) {
            return;
        }

        const reportPath = path.join(workspaceFolder.uri.fsPath, 'ion-profile-report.json');
        const report: ProfileReport = {
            timestamp: new Date().toISOString(),
            summary: this.generateSummary(),
            data: this._profileData,
        };

        await fs.writeFile(reportPath, JSON.stringify(report, null, 2));
        this._outputChannel.appendLine(`Report saved to ${reportPath}`);
    }

    public async viewReport(): Promise<void> {
        const workspaceFolder = vscode.workspace.workspaceFolders?.[0];
        if (!workspaceFolder) {
            vscode.window.showErrorMessage('No workspace folder open');
            return;
        }

        const reportPath = path.join(workspaceFolder.uri.fsPath, 'ion-profile-report.json');

        let raw: string;
        try {
            raw = await fs.readFile(reportPath, 'utf-8');
        } catch {
            vscode.window.showErrorMessage('No profiler report found. Run the profiler first.');
            return;
        }

        const reportData = JSON.parse(raw) as ProfileReport;

        const panel = vscode.window.createWebviewPanel(
            'ionProfiler',
            'Home Profiler Report',
            vscode.ViewColumn.One,
            { enableScripts: false }
        );

        panel.webview.html = this.getReportHtml(reportData);
    }

    private generateSummary(): ProfileSummary {
        const functionCalls: Map<string, FunctionStats> = new Map();
        let totalTime = 0;

        for (const entry of this._profileData) {
            if (entry.type === 'function_call') {
                const stats = functionCalls.get(entry.name) || {
                    name: entry.name,
                    callCount: 0,
                    totalTime: 0,
                    minTime: Infinity,
                    maxTime: 0,
                    avgTime: 0
                };

                stats.callCount++;
                stats.totalTime += entry.duration;
                stats.minTime = Math.min(stats.minTime, entry.duration);
                stats.maxTime = Math.max(stats.maxTime, entry.duration);
                totalTime += entry.duration;

                functionCalls.set(entry.name, stats);
            }
        }

        // Calculate averages
        for (const stats of functionCalls.values()) {
            stats.avgTime = stats.totalTime / stats.callCount;
        }

        // Sort by total time
        const sortedFunctions = Array.from(functionCalls.values())
            .sort((a, b) => b.totalTime - a.totalTime);

        return {
            totalTime,
            functionCount: functionCalls.size,
            topFunctions: sortedFunctions.slice(0, 10)
        };
    }

    private getReportHtml(reportData: ProfileReport): string {
        const safeNum = (v: unknown): number => (typeof v === 'number' && Number.isFinite(v) ? v : 0);
        const summary = reportData.summary;
        const summaryTotalTime = safeNum(summary?.totalTime);
        const totalTime = summaryTotalTime || 1; // avoid divide-by-zero in % column
        const functionCount = Math.trunc(safeNum(summary?.functionCount));
        const topFunctions = Array.isArray(summary?.topFunctions) ? summary.topFunctions : [];
        const entries = Array.isArray(reportData.data) ? reportData.data.slice(0, 100) : [];

        return `
            <!DOCTYPE html>
            <html lang="en">
            <head>
                <meta charset="UTF-8">
                <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline';">
                <meta name="viewport" content="width=device-width, initial-scale=1.0">
                <title>Home Profiler Report</title>
                <style>
                    body {
                        font-family: var(--vscode-font-family);
                        color: var(--vscode-foreground);
                        background-color: var(--vscode-editor-background);
                        padding: 20px;
                    }
                    h1, h2 {
                        color: var(--vscode-editor-foreground);
                    }
                    table {
                        border-collapse: collapse;
                        width: 100%;
                        margin-top: 20px;
                    }
                    th, td {
                        text-align: left;
                        padding: 12px;
                        border-bottom: 1px solid var(--vscode-panel-border);
                    }
                    th {
                        background-color: var(--vscode-editor-selectionBackground);
                        font-weight: bold;
                    }
                    tr:hover {
                        background-color: var(--vscode-list-hoverBackground);
                    }
                    .summary {
                        background-color: var(--vscode-textBlockQuote-background);
                        padding: 15px;
                        border-radius: 5px;
                        margin-bottom: 20px;
                    }
                    .summary-item {
                        margin: 10px 0;
                    }
                    .summary-label {
                        font-weight: bold;
                        color: var(--vscode-textPreformat-foreground);
                    }
                    .bar {
                        background-color: var(--vscode-progressBar-background);
                        height: 20px;
                        border-radius: 3px;
                        margin-top: 5px;
                    }
                </style>
            </head>
            <body>
                <h1>Home Profiler Report</h1>
                <p><em>Generated: ${escapeHtml(reportData.timestamp)}</em></p>

                <div class="summary">
                    <h2>Summary</h2>
                    <div class="summary-item">
                        <span class="summary-label">Total Time:</span> ${escapeHtml(summaryTotalTime.toFixed(2))}ms
                    </div>
                    <div class="summary-item">
                        <span class="summary-label">Functions Profiled:</span> ${escapeHtml(functionCount)}
                    </div>
                </div>

                <h2>Top Functions by Time</h2>
                <table>
                    <thead>
                        <tr>
                            <th>Function</th>
                            <th>Calls</th>
                            <th>Total Time (ms)</th>
                            <th>Avg Time (ms)</th>
                            <th>Min Time (ms)</th>
                            <th>Max Time (ms)</th>
                            <th>% of Total</th>
                        </tr>
                    </thead>
                    <tbody>
                        ${topFunctions.map((fn) => {
                            const calls = Math.trunc(safeNum(fn.callCount));
                            const fnTotal = safeNum(fn.totalTime);
                            const fnAvg = safeNum(fn.avgTime);
                            const fnMin = safeNum(fn.minTime);
                            const fnMax = safeNum(fn.maxTime);
                            const pct = (fnTotal / totalTime) * 100;
                            return `
                            <tr>
                                <td><code>${escapeHtml(fn.name)}</code></td>
                                <td>${escapeHtml(calls)}</td>
                                <td>${escapeHtml(fnTotal.toFixed(2))}</td>
                                <td>${escapeHtml(fnAvg.toFixed(2))}</td>
                                <td>${escapeHtml(fnMin.toFixed(2))}</td>
                                <td>${escapeHtml(fnMax.toFixed(2))}</td>
                                <td>${escapeHtml(pct.toFixed(1))}%</td>
                            </tr>
                        `;
                        }).join('')}
                    </tbody>
                </table>

                <h2>Call Timeline</h2>
                <div id="timeline">
                    ${entries.map((entry) => {
                        const dur = typeof entry.duration === 'number' && Number.isFinite(entry.duration)
                            ? `${entry.duration.toFixed(2)}ms`
                            : 'N/A';
                        return `
                        <div style="margin: 5px 0;">
                            <code>${escapeHtml(entry.name)}</code> - ${escapeHtml(dur)}
                        </div>
                    `;
                    }).join('')}
                </div>
            </body>
            </html>
        `;
    }

    public dispose(): void {
        this.stop();
        this._outputChannel.dispose();
        this._statusBarItem.dispose();
    }
}
