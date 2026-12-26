/// The expression a debugger evaluates when hovering `column` of `line`: the name there
/// with what it is a field of, so `props.initial` for `initial` and `props` for `props`.
export function expressionAt(line: string, column: number): { start: number; end: number } | undefined {
  if (/^\s*\\\\/.test(line)) return undefined;
  for (const match of line.matchAll(/[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*/g)) {
    const start = match.index;
    const end = start + match[0].length;
    if (column < start || column >= end) continue;

    const before = line.slice(0, start);
    // Enum literals, fields of a call's result, builtins, numbers, tags and strings.
    if (/[.@\w<]$|<\/$/.test(before)) return undefined;
    if ((before.match(/(?<!\\)"/g)?.length ?? 0) % 2 === 1) return undefined;

    const dot = line.indexOf(".", column);
    return { start, end: dot >= 0 && dot < end ? dot : end };
  }
  return undefined;
}
