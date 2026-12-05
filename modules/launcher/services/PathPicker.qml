pragma Singleton

import "../../../utils/scripts/fuzzysort.js" as Fuzzy
import QtQuick
import Quickshell
import Quickshell.Io
import Caelestia.Config
import qs.utils

Singleton {
    id: root

    property int revision: 0
    property var zoxideEntries: []
    property var baseEntries: []
    property var fdEntries: []
    property string activeFdKey: ""
    property string pendingFdQuery: ""
    property string pendingFdFilter: "all"
    property double lastBaseRefresh: 0

    readonly property var defaultExcludes: [".git", "node_modules", ".cache", ".local", ".cargo", ".npm", ".mozilla", ".nix-profile", "target", "result", ".venv", "__pycache__", ".direnv", ".devenv", ".stversions"]

    function stripPrefix(rawSearch: string): string {
        const prefix = GlobalConfig.launcher.actionPrefix;
        if (rawSearch.startsWith(`${prefix}edit `))
            return rawSearch.slice(`${prefix}edit `.length);
        if (rawSearch.startsWith(`${prefix}term `))
            return rawSearch.slice(`${prefix}term `.length);
        return rawSearch;
    }

    function parseSearch(rawSearch: string, mode: string): var {
        let text = stripPrefix(rawSearch).trim();
        let filter = mode === "term" ? "dirs" : "all";
        const sp = GlobalConfig.launcher.specialPrefix;

        if (mode !== "term") {
            if (text.startsWith(`${sp}f `)) {
                filter = "files";
                text = text.slice(`${sp}f `.length).trim();
            } else if (text.startsWith(`${sp}d `)) {
                filter = "dirs";
                text = text.slice(`${sp}d `.length).trim();
            }
        }

        return {
            query: text,
            filter
        };
    }

    function parentDir(path: string): string {
        const clean = path.length > 1 ? path.replace(/\/+$/, "") : path;
        const idx = clean.lastIndexOf("/");
        return idx > 0 ? clean.slice(0, idx) : "/";
    }

    function iconFor(name: string, isDir: bool): string {
        if (isDir)
            return "folder";

        const dot = name.lastIndexOf(".");
        const ext = dot >= 0 ? name.slice(dot + 1).toLowerCase() : "";
        switch (ext) {
        case "nix":
        case "lua":
        case "qml":
        case "rs":
        case "py":
        case "js":
        case "ts":
        case "tsx":
        case "jsx":
        case "c":
        case "h":
        case "cpp":
        case "hpp":
        case "go":
        case "java":
        case "sh":
        case "zsh":
        case "fish":
        case "bash":
        case "css":
        case "html":
        case "sql":
            return "code";
        case "json":
        case "toml":
        case "yaml":
        case "yml":
        case "xml":
        case "ini":
        case "conf":
        case "kdl":
            return "data_object";
        case "md":
        case "typ":
        case "tex":
        case "txt":
        case "org":
        case "rst":
            return "article";
        case "png":
        case "jpg":
        case "jpeg":
        case "webp":
        case "svg":
        case "gif":
            return "image";
        case "pdf":
            return "picture_as_pdf";
        default:
            return "description";
        }
    }

    function makeEntry(rawPath: string, isDir: bool, isZoxide: bool, zoxideRank: int): var {
        const clean = rawPath.length > 1 ? rawPath.replace(/\/+$/, "") : rawPath;
        const idx = clean.lastIndexOf("/");
        const name = idx >= 0 ? (clean.slice(idx + 1) || "/") : clean;
        const displayPath = Paths.shortenHome(clean);
        const parentDisplay = Paths.shortenHome(parentDir(clean));

        return {
            path: clean,
            name,
            displayPath,
            parentDisplay,
            isDir,
            isZoxide,
            zoxideRank,
            icon: iconFor(name, isDir),
            namePrepared: Fuzzy.prepare(name),
            pathPrepared: Fuzzy.prepare(displayPath)
        };
    }

    function escapeRegex(str: string): string {
        return str.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    }

    function buildFdScript(pattern: string, filter: string, searchRoot: string): string {
        const excludes = defaultExcludes.map(e => `--exclude '${e}'`).join(" ");
        let typeFlags = "";
        if (filter === "dirs")
            typeFlags = "--type d";
        else if (filter === "files")
            typeFlags = "--type f";
        else
            typeFlags = "--type d --type f";

        return `
            args=(--hidden --ignore-case --full-path --max-depth 6 --max-results 45 --color never ${typeFlags} ${excludes})
            if [ -f "$HOME/.config/frost/global_ignores" ]; then
                args+=(--ignore-file "$HOME/.config/frost/global_ignores")
            fi
            while IFS= read -r p; do
                [ -z "$p" ] && continue
                if [ -d "$p" ]; then
                    printf 'D\\t%s\\n' "$p"
                else
                    printf 'F\\t%s\\n' "$p"
                fi
            done < <(fd "\${args[@]}" -- "$1" "$2" 2>/dev/null)
        `;
    }

    function reload(mode: string): void {
        fdDebounce.stop();
        if (fdProc.running)
            fdProc.running = false;
        fdEntries = [];
        activeFdKey = "";

        if (!zoxideProc.running)
            zoxideProc.running = true;

        const now = Date.now();
        if (!baseDirsProc.running && (baseEntries.length === 0 || now - lastBaseRefresh > 30000))
            baseDirsProc.running = true;

        revision++;
    }

    function updateSearch(rawSearch: string, mode: string): void {
        const parsed = parseSearch(rawSearch, mode);
        const q = parsed.query;
        const filter = parsed.filter;

        if (q.length < 2) {
            fdDebounce.stop();
            if (fdProc.running)
                fdProc.running = false;
            if (fdEntries.length > 0 || activeFdKey !== "") {
                fdEntries = [];
                activeFdKey = "";
                revision++;
            }
            return;
        }

        const key = `${filter}:${q}`;
        if (key === activeFdKey)
            return;

        pendingFdQuery = q;
        pendingFdFilter = filter;
        fdDebounce.restart();
    }

    function query(rawSearch: string, mode: string): var {
        void revision;

        const parsed = parseSearch(rawSearch, mode);
        const q = parsed.query;
        const filter = parsed.filter;

        const seen = {};
        const pool = [];

        if (filter !== "files") {
            for (const entry of zoxideEntries) {
                if (!seen[entry.path]) {
                    seen[entry.path] = true;
                    pool.push(entry);
                }
            }
            for (const entry of baseEntries) {
                if (!seen[entry.path]) {
                    seen[entry.path] = true;
                    pool.push(entry);
                }
            }
        }

        for (const entry of fdEntries) {
            if (filter === "dirs" && !entry.isDir)
                continue;
            if (filter === "files" && entry.isDir)
                continue;
            if (!seen[entry.path]) {
                seen[entry.path] = true;
                pool.push(entry);
            }
        }

        if (!q)
            return pool.slice(0, 40);

        const results = Fuzzy.go(q, pool, {
            keys: ["namePrepared", "pathPrepared"],
            limit: 40,
            scoreFn: r => {
                const base = Math.max(r[0].score, r[1].score * 0.85);
                if (base <= 0)
                    return 0;
                const zoxideBoost = r.obj.isZoxide ? Math.max(0, 0.08 - r.obj.zoxideRank * 0.002) : 0;
                const dirBoost = r.obj.isDir ? 0.02 : 0;
                return Math.min(1, base * 0.9 + zoxideBoost + dirBoost);
            }
        });

        return results.map(r => r.obj);
    }

    function open(entry: var, mode: string): void {
        if (!entry || !entry.path)
            return;

        const targetPath = entry.path;
        const isDir = entry.isDir;
        const targetDir = isDir ? targetPath : parentDir(targetPath);
        const configuredTerm = GlobalConfig.general.apps.terminal;
        const terminal = configuredTerm && configuredTerm.length > 0 ? [...configuredTerm] : ["kitty"];
        const editor = Quickshell.env("EDITOR") || "nvim";

        Quickshell.execDetached(["zoxide", "add", targetDir]);

        if (mode === "term") {
            Quickshell.execDetached({
                command: terminal,
                workingDirectory: targetDir
            });
        } else {
            const cmd = isDir ? [...terminal, "-e", editor] : [...terminal, "-e", editor, targetPath];
            Quickshell.execDetached({
                command: cmd,
                workingDirectory: targetDir
            });
        }
    }

    function openLiteral(rawSearch: string, mode: string): bool {
        const parsed = parseSearch(rawSearch, mode);
        const text = parsed.query;
        if (!text.startsWith("/") && !text.startsWith("~/"))
            return false;

        const expanded = text.startsWith("~/") ? `${Paths.home}/${text.slice(2)}` : text;
        const isDir = text.endsWith("/");
        open(makeEntry(expanded, isDir, false, 999), mode);
        return true;
    }

    Timer {
        id: fdDebounce

        interval: 90
        onTriggered: {
            const q = root.pendingFdQuery;
            const filter = root.pendingFdFilter;
            if (q.length < 2)
                return;

            root.activeFdKey = `${filter}:${q}`;

            let searchRoot = Paths.home;
            let patternInput = q;
            if (q.startsWith("/") || q.startsWith("~/")) {
                const expanded = q.startsWith("~/") ? `${Paths.home}/${q.slice(2)}` : q;
                const slash = expanded.lastIndexOf("/");
                if (slash > 0) {
                    searchRoot = expanded.slice(0, slash);
                    patternInput = expanded.slice(slash + 1);
                }
            }

            const tokens = patternInput.trim().split(/\s+/).filter(t => t.length > 0).map(t => root.escapeRegex(t));
            const regex = tokens.length > 0 ? tokens.join(".*") : ".";

            if (fdProc.running)
                fdProc.running = false;
            fdProc.command = ["bash", "-c", root.buildFdScript(regex, filter, searchRoot), "--", regex, searchRoot];
            fdProc.running = true;
        }
    }

    Process {
        id: zoxideProc

        command: ["zoxide", "query", "-l"]
        stdout: StdioCollector {
            onStreamFinished: {
                const lines = text.trim().split("\n").filter(l => l.length > 0);
                root.zoxideEntries = lines.map((p, idx) => root.makeEntry(p, true, true, idx));
                root.revision++;
            }
        }
    }

    Process {
        id: baseDirsProc

        command: ["bash", "-c", `
            args=(--hidden --max-depth 3 --type d --color never ${root.defaultExcludes.map(e => `--exclude '${e}'`).join(" ")})
            if [ -f "$HOME/.config/frost/global_ignores" ]; then
                args+=(--ignore-file "$HOME/.config/frost/global_ignores")
            fi
            fd "\${args[@]}" . "$HOME" 2>/dev/null
        `]
        stdout: StdioCollector {
            onStreamFinished: {
                const lines = text.trim().split("\n").filter(l => l.length > 0);
                lines.sort((a, b) => {
                    const da = a.split("/").length;
                    const db = b.split("/").length;
                    return da !== db ? da - db : a.localeCompare(b);
                });
                root.baseEntries = lines.map(p => root.makeEntry(p, true, false, 999));
                root.lastBaseRefresh = Date.now();
                root.revision++;
            }
        }
    }

    Process {
        id: fdProc

        stdout: StdioCollector {
            onStreamFinished: {
                const lines = text.trim().split("\n").filter(l => l.length > 0);
                const parsed = [];
                for (const line of lines) {
                    const tab = line.indexOf("\t");
                    if (tab < 0)
                        continue;
                    const isDir = line.slice(0, tab) === "D";
                    const p = line.slice(tab + 1);
                    if (p)
                        parsed.push(root.makeEntry(p, isDir, false, 999));
                }
                root.fdEntries = parsed;
                root.revision++;
            }
        }
    }
}
