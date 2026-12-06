export declare class McpStdioClient {
  constructor(command: string, args?: string[], env?: Record<string, string> | null);
  start(): Promise<void>;
  listTools(): Promise<Array<Record<string, unknown>>>;
  callTool(name: string, args?: Record<string, unknown>): Promise<string>;
  close(): void;
}

export interface ComputerOptions {
  pluginRoot?: string;
}

export declare class Computer {
  readonly root: string;
  constructor(opts?: ComputerOptions);
  call(server: "desktop" | "display" | "browser" | "vm" | "gemini", tool: string, args?: Record<string, unknown>): Promise<string>;
  info(): Promise<string>;
  apps(): Promise<string>;
  windows(pid: number): Promise<string>;
  tree(pid: number, opts?: Record<string, unknown>): Promise<string>;
  find(pid: number, query: string, opts?: Record<string, unknown>): Promise<string>;
  observe(pid: number, opts?: Record<string, unknown>): Promise<string>;
  perceive(opts?: Record<string, unknown>): Promise<string>;
  click(opts?: Record<string, unknown>): Promise<string>;
  setText(ref: string, text: string, opts?: Record<string, unknown>): Promise<string>;
  typeText(pid: number, text: string, opts?: Record<string, unknown>): Promise<string>;
  pressKey(pid: number, key: string, modifiers?: string[], opts?: Record<string, unknown>): Promise<string>;
  hotkey(pid: number, chord: string, opts?: Record<string, unknown>): Promise<string>;
  hover(opts?: Record<string, unknown>): Promise<string>;
  scroll(opts?: Record<string, unknown>): Promise<string>;
  drag(opts?: Record<string, unknown>): Promise<string>;
  menu(pid: number, clickPath?: string): Promise<string>;
  screenshot(opts?: Record<string, unknown>): Promise<string>;
  clipboardRead(): Promise<string>;
  clipboardWrite(opts?: Record<string, unknown>): Promise<string>;
  record(action?: string, opts?: Record<string, unknown>): Promise<string>;
  replay(sessionId: string, opts?: Record<string, unknown>): Promise<string>;
  pip(action?: string, opts?: Record<string, unknown>): Promise<string>;
  cursor(action?: string, opts?: Record<string, unknown>): Promise<string>;
  control(action?: string, opts?: Record<string, unknown>): Promise<string>;
  launchApp(app: string, opts?: Record<string, unknown>): Promise<string>;
  restartApp(target: string, opts?: Record<string, unknown>): Promise<string>;
  hostTabs(browser?: string): Promise<Record<string, unknown>>;
  attachHostBrowser(mode?: "sandbox" | "host", opts?: Record<string, unknown>): Promise<Record<string, unknown>>;
  browserNavigate(url: string): Promise<string>;
  browserSnapshot(opts?: Record<string, unknown>): Promise<string>;
  vmStatus(): Promise<Record<string, unknown>>;
  vmAssessRisk(task: string, opts?: Record<string, unknown>): Promise<Record<string, unknown>>;
  vmCreate(name: string, opts?: Record<string, unknown>): Promise<Record<string, unknown>>;
  vmDestroy(name: string): Promise<Record<string, unknown>>;
  close(): void;
}
