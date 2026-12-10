export type LogLevel = 'debug' | 'info' | 'warn' | 'error' | 'silent';

const LEVEL_PRIORITY: Record<LogLevel, number> = {
  debug: 10,
  info: 20,
  warn: 30,
  error: 40,
  silent: 50,
};

const DEFAULT_LEVEL: LogLevel = 'silent';

let currentLevel: LogLevel = DEFAULT_LEVEL;

function isLogLevel(value: unknown): value is LogLevel {
  return (
    typeof value === 'string' &&
    Object.prototype.hasOwnProperty.call(LEVEL_PRIORITY, value)
  );
}

function dateFormatter(d: Date): string {
  return (
    d.getFullYear() +
    '.' +
    (d.getMonth() + 1) +
    '.' +
    d.getDate() +
    ' ' +
    d.getHours() +
    ':' +
    d.getMinutes() +
    ':' +
    d.getSeconds() +
    '.' +
    d.getMilliseconds()
  );
}

function consoleMethod(
  level: Exclude<LogLevel, 'silent'>,
): (...args: unknown[]) => void {
  if (level === 'debug') {
    return console.log.bind(console);
  }
  if (level === 'info') {
    return console.info.bind(console);
  }
  if (level === 'warn') {
    return console.warn.bind(console);
  }
  return console.error.bind(console);
}

export function getLogLevel(): LogLevel {
  return currentLevel;
}

export function setLogLevel(level: unknown): LogLevel {
  if (isLogLevel(level)) {
    currentLevel = level;
    return currentLevel;
  }
  // Invalid value: ignore and keep the current level.
  // Log one warn if the level allows it.
  if (LEVEL_PRIORITY[currentLevel] <= LEVEL_PRIORITY.warn) {
    consoleMethod('warn')(
      '[' +
        dateFormatter(new Date()) +
        '] JsonAdapter: invalid log level ignored: ' +
        String(level),
    );
  }
  return currentLevel;
}

export function shouldLog(level: Exclude<LogLevel, 'silent'>): boolean {
  return LEVEL_PRIORITY[level] >= LEVEL_PRIORITY[currentLevel];
}

export function logAt(level: Exclude<LogLevel, 'silent'>, msg: unknown): void {
  if (!shouldLog(level)) {
    return;
  }
  consoleMethod(level)('[' + dateFormatter(new Date()) + '] ' + msg);
}

export function resetLogLevel(): void {
  currentLevel = DEFAULT_LEVEL;
}
