//! Crash triage: run a program in a subprocess, parse the sanitizer report into a signature,
//! bucket crashes, and minimize reproducers.
use crate::program::Program;
use serde::Serialize;
use std::collections::BTreeMap;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

#[derive(Clone, Debug, Serialize, PartialEq)]
pub struct Report {
    pub crashed: bool,
    pub kind: String,
    pub endpoint: Option<String>,
    pub node: Option<usize>,
    pub frames: Vec<String>,
    pub signature: String,
    pub signature_fn: String,
    pub summary: String,
    /// wall time of the run, worker start-up included
    pub elapsed_ms: u64,
    #[serde(skip)]
    pub output: String,
}

fn skip_frame(func: &str, loc: &str) -> bool {
    const PFX: &[&str] = &[
        "__rust_try", "std::panicking", "std::panic::", "core::ops::function", "core::panicking", "core::ptr::",
        "<core::", "<alloc::", "<std::", "alloc::", "__asan", "__interceptor", "___interceptor", "__sanitizer", "__ubsan", "__lsan", "stitch::", "stitch_", "std::",
        "__libc", "abort", "raise", "__pthread", "_start", "main", "libafl", "__cxa", "__gxx", "operator new",
        "operator delete", "pthread_kill", "gsignal", "__GI_", "__assert", "__interceptor_", "malloc", "calloc",
        "realloc", "free", "memcpy", "memmove", "memset", "strlen", "strcpy", "strcmp", "strncmp", "memcmp",
    ];
    if PFX.iter().any(|p| func.starts_with(p)) {
        return true;
    }
    loc.contains("/runtime/src/") || loc.contains("libc.so") || loc.contains("compiler-rt") || loc.contains("libstdc++")
        || loc.contains("/rustc/") || loc.contains("/stitch/rust/")
        // Swift: the standard library (mangled $sS / $ss), compiler-generated thunks, the Stitch package
        || loc.contains("<compiler-generated>") || loc.contains("/stitch/swift/") || loc.contains("/stitch/cpp-runtime/")
        || func.starts_with("$sS") || func.starts_with("$ss") || func.starts_with("$s6Stitch") || func == "worker_main"
        // Objective-C: the runtime (libobjc2), GNUstep Base and the Stitch layer
        || loc.contains("libobjc.so") || loc.contains("libgnustep-base") || loc.contains("/usr/src/gnustep/")
        || loc.contains("/stitch/objc/")
        // Lean: the runtime (its shared libraries, the inline functions of lean.h), the Stitch
        // package, the stub's registration, and the thread the runtime starts for `main`
        || func.starts_with("lean::") || func.starts_with("lp_Stitch_") || func.starts_with("l_Stitch_")
        || func.contains("_Stitch_register___at_")
        || func.starts_with("asan_thread_start") || func.starts_with("pthread_create")
        || func.contains("libleanshared") || loc.contains("libleanshared")
        || func.contains("libInit_shared") || loc.contains("libInit_shared")
        || loc.contains("/include/lean/")
        || loc.contains("/stitch/lean/") || loc.contains("/.stitch/lean-build/Stitch/")
}

/// "-[Class(Category) selector:]" / "+[Class sel]": an Objective-C method name, kept whole
/// (it contains spaces and parentheses).
fn objc_method(func: &str) -> bool {
    (func.starts_with("-[") || func.starts_with("+[")) && func.ends_with(']')
}

fn normalize(msg: &str) -> String {
    // drop addresses and numbers so similar messages bucket together
    let mut o = String::new();
    let mut prev_digit = false;
    for c in msg.chars() {
        if c.is_ascii_digit() {
            if !prev_digit {
                o.push('N');
            }
            prev_digit = true;
        } else {
            prev_digit = false;
            o.push(c);
        }
    }
    o.replace("0xN", "ADDR").chars().take(120).collect()
}

/// A panic message as a bucket kind (same rule as the Go runtime's shortMsg).
fn go_short(msg: &str) -> String {
    let flat = msg.replace('\n', " ");
    let mut k: String = flat.chars().take(48).collect();
    if flat.chars().count() > 48 {
        if let Some(i) = k.rfind(' ').filter(|&i| i > 0) {
            k.truncate(i);
        }
    }
    normalize(&k.replace(": ", " - ")).trim().trim_end_matches(|c| c == ' ' || c == '-' || c == ':').to_string()
}

/// A Go panic or fatal error printed by the Go runtime (the worker died): kind and frames.
fn go_runtime_report(output: &str) -> Option<(String, Vec<String>)> {
    let lines: Vec<&str> = output.lines().collect();
    let head = lines.iter().position(|l| l.starts_with("panic: ") || l.starts_with("fatal error: "))?;
    let l = lines[head];
    let kind = if let Some(k) = l.strip_prefix("fatal error: ") {
        k.trim().to_string()
    } else {
        let msg = l["panic: ".len()..].trim();
        match msg.strip_prefix("runtime error: ") {
            Some(k) => {
                let k = k.split(|c| c == '[' || c == ':').next().unwrap_or(k).trim();
                k.strip_prefix("invalid memory address or ").unwrap_or(k).to_string()
            }
            None => format!("panic {}", go_short(msg)),
        }
    };
    let mut i = head + 1;
    while i < lines.len() && !(lines[i].starts_with("goroutine ") && lines[i].contains("[running")) {
        i += 1;
    }
    i += 1;
    let mut frames = vec![];
    while i + 1 < lines.len() && !lines[i].trim().is_empty() && frames.len() < 3 {
        let func = lines[i].trim();
        let loc = lines[i + 1].trim();
        i += 2;
        let name = func.rsplit_once('(').map(|x| x.0).unwrap_or(func);
        let name = if name.ends_with(')') || name.ends_with('.') { func.split("({").next().unwrap_or(func) } else { name };
        if name.starts_with("runtime.") || name.starts_with("reflect.") || name.starts_with("stitch.") || name.starts_with("main.")
            || func.contains("created by")
        {
            continue;
        }
        let short = name.rsplit('/').next().unwrap_or(name).replace("(*", "").replace(['(', ')'], "").replace("%2e", ".");
        let path = loc.split_whitespace().next().unwrap_or(loc);
        let file = path.rsplit('/').next().unwrap_or(path);
        frames.push(format!("{short} {file}"));
    }
    Some((kind, frames))
}

/// Demangle Swift names ($s...) in "func location" frames with swift-demangle, when it exists.
fn demangle_swift(frames: &mut [String]) {
    let names: Vec<String> =
        frames.iter().filter_map(|f| f.split(' ').next()).filter(|n| n.starts_with("$s")).map(String::from).collect();
    if names.is_empty() {
        return;
    }
    let Ok(out) = Command::new("swift-demangle").arg("--simplified").arg("--compact").args(&names).output() else { return };
    let text = String::from_utf8_lossy(&out.stdout);
    let demangled: Vec<&str> = text.lines().collect();
    if demangled.len() != names.len() {
        return;
    }
    let map: std::collections::HashMap<&str, &str> = names.iter().map(|s| s.as_str()).zip(demangled).collect();
    for f in frames.iter_mut() {
        let (func, rest) = f.split_once(' ').unwrap_or((f.as_str(), ""));
        if let Some(d) = map.get(func) {
            // "method(_:_:)" -> the name (the CLI cuts reproducer output the same way)
            let d = d.split('(').next().unwrap_or(d);
            *f = format!("{d} {rest}");
        }
    }
}

/// Stack exhaustion, as each language reports it.
pub fn is_stack_overflow(kind: &str, summary: &str) -> bool {
    const KINDS: [&str; 7] = ["stack-overflow", "StackOverflowError", "RecursionError", "SystemStackError", "stack overflow",
        "overflowed its stack", "stack exceeds"];
    KINDS.iter().any(|k| kind.contains(k)) || summary.contains("Maximum call stack size exceeded")
}

pub fn parse_report(output: &str, status_crashed: bool, timed_out: bool) -> Report {
    let mut kind = String::new();
    let mut summary = String::new();
    let mut frames = vec![];
    let mut endpoint = None;
    let mut node = None;
    let mut in_stack = false;
    let mut stack_done = false;
    let mut died: Option<String> = None;
    // a language runtime reported an exception (Objective-C aborts after it, so a sanitizer's
    // ABRT report follows): the exception is the kind
    let mut lang_exception = false;
    // Swift: "Fatal error: <message>" (fatalError, -Onone checks) or a trap frame named
    // "Swift runtime failure: <message>" (-O checks): the message is the kind
    let mut swift_failure: Option<String> = None;
    // Lean: "PANIC at <declaration> <module>:<line>:<column>: <message>" or "INTERNAL PANIC:
    // <message>", then the runtime aborts (LEAN_ABORT_ON_PANIC): the message is the kind
    let mut lean_panic: Option<String> = None;
    for line in output.lines() {
        let l = line.trim();
        if let Some(rest) = l.strip_prefix("PANIC at ") {
            let msg = rest.split_once(": ").map(|x| x.1).unwrap_or(rest);
            lean_panic.get_or_insert_with(|| format!("panic: {}", normalize(msg)));
            continue;
        }
        if let Some(rest) = l.strip_prefix("INTERNAL PANIC: ") {
            lean_panic.get_or_insert_with(|| format!("panic: {}", normalize(rest)));
            continue;
        }
        // Lean: an array index (`xs[i]!`), reported by the runtime itself
        if l == "Error: index out of bounds" {
            lean_panic.get_or_insert_with(|| "panic: index out of bounds".to_string());
            continue;
        }
        if let Some(i) = l.find("Fatal error: ") {
            swift_failure.get_or_insert_with(|| normalize(&l[i + "Fatal error: ".len()..]));
        }
        if let Some(i) = l.find(" in Swift runtime failure: ") {
            let msg = &l[i + " in Swift runtime failure: ".len()..];
            let msg = msg.rsplit_once(" <compiler-generated>").map(|x| x.0).unwrap_or(msg);
            let msg = msg.rsplit_once(" /").map(|x| x.0).unwrap_or(msg);
            swift_failure.get_or_insert_with(|| normalize(msg));
            continue;
        }
        if let Some(rest) = l.strip_prefix("[stitch] #") {
            if let Some((num, after)) = rest.split_once(' ') {
                if let Ok(n) = num.parse::<usize>() {
                    node = Some(n);
                    let name: String = after.chars().take_while(|c| *c != '(' && *c != ':').collect();
                    endpoint = Some(name);
                }
            }
            continue;
        }
        if let Some(rest) = l.strip_prefix("[stitch] WORKER DIED (") {
            // a worker language's process ended (exit(), a fatal signal): used below when nothing
            // else explains it (a Go panic is also a worker that died)
            // "exit N)": named like a reproducer that exits without a report, so both agree
            died = Some(format!("crash ({}, no error report)", rest.trim_end_matches(')')));
            continue;
        }
        if let Some(rest) = l.strip_prefix("[stitch] CHECK FAILED: ") {
            let what = rest.rsplit_once(" (node").map(|x| x.0).unwrap_or(rest);
            kind = format!("check failed: {what}");
            summary = l.to_string();
            continue;
        }
        if let Some(rest) = l.strip_prefix("[stitch] UNCAUGHT EXCEPTION in ") {
            kind = format!("uncaught exception: {}", normalize(rest.split_once(": ").map(|x| x.1).unwrap_or(rest)));
            summary = l.to_string();
            continue;
        }
        if let Some(rest) = l.strip_prefix("[stitch] EXCEPTION in ") {
            // language runtimes: "<stub>: <kind>: <message>", then innermost-first frames
            let (ep, after) = rest.split_once(": ").unwrap_or((rest, ""));
            let k = after.split_once(": ").map(|x| x.0).unwrap_or(after);
            kind = if k.is_empty() { "exception".into() } else { normalize(k) };
            lang_exception = true;
            if endpoint.is_none() {
                endpoint = Some(ep.to_string());
            }
            summary = l.to_string();
            in_stack = true;
            continue;
        }
        if let Some(i) = l.find("ERROR: AddressSanitizer: ") {
            let rest = &l[i + "ERROR: AddressSanitizer: ".len()..];
            let k = rest.split_whitespace().next().unwrap_or("unknown");
            let k = if k == "SEGV" || rest.starts_with("SEGV") { "SEGV" } else { k };
            // (the ABRT of a runtime that aborts after reporting an exception is not the bug)
            if kind.is_empty() || !kind.starts_with("check failed") && !kind.starts_with("uncaught") && !(lang_exception && k == "ABRT") {
                kind = k.to_string();
                summary = l[i..].to_string();
            }
            in_stack = true;
            continue;
        }
        if l.contains("runtime error: ") && kind.is_empty() {
            let (loc, msg) = l.split_once(": runtime error: ").unwrap_or(("", l));
            kind = format!("ubsan: {}", normalize(msg));
            summary = l.to_string();
            let file = loc.rsplit('/').next().unwrap_or(loc);
            frames.push(format!("at {file}"));
            in_stack = true;
            continue;
        }
        if l.starts_with("READ of size") || l.starts_with("WRITE of size") {
            if !kind.contains(' ') && !kind.is_empty() {
                let rw = if l.starts_with("READ") { "READ" } else { "WRITE" };
                kind = format!("{kind} {rw}");
            }
            continue;
        }
        if in_stack && !stack_done {
            if let Some(rest) = l.strip_prefix('#') {
                // "#0 0x55 in func /path/file.c:12:3"
                let parts: Vec<&str> = rest.splitn(4, ' ').collect();
                if parts.len() >= 4 && parts[2] == "in" {
                    let tail = parts[3];
                    let (func, loc) = match tail.rfind(" /") {
                        Some(p) => (&tail[..p], &tail[p + 1..]),
                        None => match tail.rfind(" (") {
                            Some(p) => (&tail[..p], &tail[p + 1..]),
                            None => (tail, ""),
                        },
                    };
                    // stub bodies inlined into the reflection invoker: name the stub
                    if let Some(p) = func.find("Endpoint<&") {
                        let name: String =
                            func[p + 10..].chars().take_while(|c| c.is_alphanumeric() || *c == '_' || *c == ':').collect();
                        if frames.len() < 3 && !name.is_empty() {
                            frames.push(format!("{name} (stub)"));
                        }
                        continue;
                    }
                    // Objective-C: the generated trampoline that calls the stub; the runtime is below
                    if func.starts_with("stitch_invoke_") {
                        stack_done = true;
                        continue;
                    }
                    let func = func.strip_prefix("void ").unwrap_or(func);
                    // Rust legacy mangling: drop the ::h<16 hex> suffix
                    let func = match func.rfind("::h") {
                        Some(i) if func.len() - i == 19 && func[i + 3..].chars().all(|c| c.is_ascii_hexdigit()) => &func[..i],
                        _ => func,
                    };
                    // Lean: the generated C of the harness package (a stub, or a reproducer's main)
                    if loc.contains("/.stitch/lean-build/pkg/.lake/build/ir/") && !skip_frame(func, loc) {
                        // "lp_stitch__harness_byte__at___boxed" ("l_byte__at___boxed" before Lean
                        // named packages in symbols): the stub byte_at ("__" is "_", a suffix
                        // starts at "___"). The Lean `main` is the harness's own.
                        if func == "_lean_main" {
                            continue;
                        }
                        let name = func.strip_prefix("lp_stitch__harness_").or_else(|| func.strip_prefix("l_")).unwrap_or(func);
                        let name = name.split("___").next().unwrap_or(name);
                        let frame = format!("{} (stub)", name.replace("__", "_"));
                        if frames.len() < 3 && frames.last() != Some(&frame) {
                            frames.push(frame);
                        }
                        continue;
                    }
                    if !skip_frame(func, loc) && frames.len() < 3 {
                        let file = loc.rsplit('/').next().unwrap_or(loc);
                        let file = file.split(' ').next().unwrap_or(file);
                        let fname = if objc_method(func) { func } else { func.split('(').next().unwrap_or(func) };
                        frames.push(format!("{fname} {file}"));
                    }
                }
            } else if l.is_empty() && !frames.is_empty() {
                stack_done = true;
            }
        }
    }
    if kind.is_empty() && !output.contains("[stitch] EXCEPTION in ") {
        if let Some((k, f)) = go_runtime_report(output) {
            kind = k;
            frames = f;
        }
    }
    if kind.is_empty() {
        if let Some(d) = died {
            kind = d;
        }
    }
    if let Some(f) = swift_failure {
        if kind.is_empty() || kind.starts_with("TRAP") || kind.starts_with("ILL") || kind == "ABRT" {
            kind = f;
        }
    }
    if let Some(p) = lean_panic {
        if kind.is_empty() || kind == "ABRT" {
            kind = p;
        }
    }
    demangle_swift(&mut frames);
    let crashed = status_crashed || timed_out || !kind.is_empty();
    if timed_out {
        kind = "timeout".into();
    } else if crashed && kind.is_empty() {
        // a process that died without a report (a signal, an exit, a killed worker)
        kind = "crash (no error report)".into();
    }
    // bucket signature: kind + top frame with its line + next two frames (function + file);
    // `signature_fn` drops the line (stable across library versions, used by bisect).
    // A stack overflow ends wherever the stack runs out, so its frames would split one bug into
    // many buckets: it is bucketed by the stub instead (keep in sync with the CLI's reports.py).
    let overflow = is_stack_overflow(&kind, &summary);
    let mut signature_fn = kind.clone();
    if kind.starts_with("check failed") || kind.starts_with("uncaught") || kind == "timeout" || frames.is_empty() || overflow {
        if let Some(e) = &endpoint {
            signature_fn.push_str(&format!(" | in {e}"));
        }
    }
    let mut signature = signature_fn.clone();
    let sig_frames: &[String] = if overflow { &[] } else { &frames };
    // frames are "func location": drop ":col" (first frame) or ":line:col" from the location only,
    // since function names may contain "::"
    fn strip_pos(f: &str, keep_line: bool) -> String {
        let Some((func, loc)) = f.rsplit_once(' ') else { return f.to_string() };
        let mut parts: Vec<&str> = loc.split(':').collect();
        let keep = if keep_line { 2 } else { 1 };
        while parts.len() > keep && parts.last().map(|p| !p.is_empty() && p.chars().all(|c| c.is_ascii_digit())).unwrap_or(false) {
            parts.pop();
        }
        format!("{func} {}", parts.join(":"))
    }
    for (i, f) in sig_frames.iter().take(3).enumerate() {
        signature.push_str(" | ");
        signature.push_str(&if i == 0 { strip_pos(f, true) } else { strip_pos(f, false) });
        signature_fn.push_str(" | ");
        signature_fn.push_str(&strip_pos(f, false));
    }
    Report { crashed, kind, endpoint, node, frames, signature, signature_fn, summary, elapsed_ms: 0, output: output.to_string() }
}

/// Run `self exec --trace FILE` in a subprocess and parse the outcome.
pub fn run_file(file: &Path, timeout: Duration) -> Report {
    let exe = std::env::current_exe().unwrap_or_else(|_| PathBuf::from("/proc/self/exe"));
    let mut child = match Command::new(exe)
        .arg("exec")
        .arg("--trace")
        .arg(file)
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
    {
        Ok(c) => c,
        Err(e) => {
            return Report {
                crashed: false,
                kind: format!("spawn failed: {e}"),
                endpoint: None,
                node: None,
                frames: vec![],
                signature: String::new(),
                signature_fn: String::new(),
                summary: String::new(),
                elapsed_ms: 0,
                output: String::new(),
            }
        }
    };
    let mut stderr = child.stderr.take().unwrap();
    let reader = std::thread::spawn(move || {
        let mut s = vec![];
        let _ = stderr.read_to_end(&mut s);
        String::from_utf8_lossy(&s).into_owned()
    });
    let start = Instant::now();
    let mut timed_out = false;
    let status = loop {
        match child.try_wait() {
            Ok(Some(st)) => break Some(st),
            Ok(None) => {
                if start.elapsed() > timeout {
                    let _ = child.kill();
                    timed_out = true;
                    break child.wait().ok();
                }
                std::thread::sleep(Duration::from_millis(5));
            }
            Err(_) => break None,
        }
    };
    let output = reader.join().unwrap_or_default();
    let crashed = status.map(|s| !s.success()).unwrap_or(true);
    let mut out = output;
    if out.len() > 200_000 {
        out.truncate(200_000);
    }
    let mut r = parse_report(&out, crashed && !timed_out, timed_out);
    if r.kind.starts_with("crash (") && r.kind.ends_with("no error report)") {
        // say how it ended (an exit status, or a signal as the shell reports it: 128 + N, as the
        // CLI's parser does) and keep the last lines it printed: a worker killed for memory, or an
        // exit() in the library, otherwise leaves nothing to go on
        use std::os::unix::process::ExitStatusExt;
        let code = status.and_then(|s| s.code().or_else(|| s.signal().map(|n| 128 + n)));
        if let (Some(c), true) = (code, r.kind == "crash (no error report)") {
            let kind = format!("crash (exit {c}, no error report)");
            r.signature = r.signature.replacen(&r.kind, &kind, 1);
            r.signature_fn = r.signature_fn.replacen(&r.kind, &kind, 1);
            r.kind = kind;
        }
        let tail: Vec<&str> = out.lines().map(str::trim).filter(|l| !l.is_empty() && !l.starts_with("[stitch]")).collect();
        if !tail.is_empty() {
            r.summary = tail[tail.len().saturating_sub(3)..].join(" | ").chars().take(300).collect();
        }
    }
    r.elapsed_ms = start.elapsed().as_millis() as u64;
    r
}

/// Time to start a worker and run a program with no calls (the fastest of three runs).
pub fn startup_time() -> Duration {
    let f = std::env::temp_dir().join(format!("stitch-empty-{}.stp", std::process::id()));
    let _ = std::fs::write(&f, Program::default().serialize());
    let t = (0..3).map(|_| run_file(&f, Duration::from_secs(30)).elapsed_ms).min().unwrap_or(0);
    let _ = std::fs::remove_file(&f);
    Duration::from_millis(t)
}

/// Run a program; with `hang` (the campaign's per-execution timeout), a program that finishes but
/// spends longer than `hang` in its calls is run again and stopped at that point, which reports a
/// timeout in the call that was running. (Saved timeouts would otherwise finish under the long
/// triage limit and be dropped.)
pub fn run_file_hang(file: &Path, timeout: Duration, hang: Option<(Duration, Duration)>) -> Report {
    let r = run_file(file, timeout);
    let Some((hang, startup)) = hang else { return r };
    if r.crashed || Duration::from_millis(r.elapsed_ms) <= startup + hang {
        return r;
    }
    let again = run_file(file, startup + hang);
    if again.crashed {
        again
    } else {
        r
    }
}

/// `*.stp` files, ignoring LibAFL's hidden lock files (`.name.stp`).
pub fn is_program_file(p: &Path) -> bool {
    p.extension().map(|x| x == "stp").unwrap_or(false)
        && !p.file_name().map(|n| n.to_string_lossy().starts_with('.')).unwrap_or(true)
}

#[derive(Serialize)]
pub struct Bucket {
    pub signature: String,
    pub kind: String,
    pub endpoint: Option<String>,
    pub frames: Vec<String>,
    pub summary: String,
    pub count: usize,
    pub example: String,
    pub example_nodes: usize,
    pub files: Vec<String>,
    /// [runs that crashed the same way, runs] for the example (3 runs; not for timeouts, which
    /// depend on load): fewer than all means the crash is flaky
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reproduced: Option<[u32; 2]>,
}

/// Bucket every program in `crash_dir` by signature. Results are cached per file in
/// `<crash_dir>/../triage-cache.json`.
pub fn triage_dir(crash_dir: &Path, timeout: Duration, hang: Option<Duration>) -> Vec<Bucket> {
    let cache_path = crash_dir.parent().unwrap_or(crash_dir).join("triage-cache.json");
    let mut cache: BTreeMap<String, serde_json::Value> =
        std::fs::read(&cache_path).ok().and_then(|d| serde_json::from_slice(&d).ok()).unwrap_or_default();
    // results are only valid for the binary that produced them
    let exe_id = std::env::current_exe()
        .ok()
        .and_then(|p| std::fs::metadata(p).ok())
        .map(|m| format!("{}-{:?}-{:?}", m.len(), m.modified().ok(), hang))
        .unwrap_or_default();
    let mut startup: Option<Duration> = None;
    if cache.get("__binary__").and_then(|v| v.as_str()) != Some(exe_id.as_str()) {
        cache.clear();
        cache.insert("__binary__".into(), serde_json::Value::String(exe_id));
    }
    let mut files: Vec<PathBuf> = std::fs::read_dir(crash_dir)
        .map(|rd| rd.flatten().map(|e| e.path()).filter(|p| is_program_file(p)).collect())
        .unwrap_or_default();
    files.sort();
    // rerun the programs not in the cache, several at a time (each run is its own process);
    // STITCH_TRIAGE_JOBS overrides the default of min(cores, 8)
    let todo: Vec<&PathBuf> =
        files.iter().filter(|f| !cache.contains_key(&*f.file_name().unwrap().to_string_lossy())).collect();
    if !todo.is_empty() {
        let h = hang.map(|h| (h, *startup.get_or_insert_with(startup_time)));
        let jobs = std::env::var("STITCH_TRIAGE_JOBS")
            .ok()
            .and_then(|v| v.parse::<usize>().ok())
            .unwrap_or_else(|| std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1).min(8))
            .max(1);
        let next = std::sync::atomic::AtomicUsize::new(0);
        let results = std::sync::Mutex::new(Vec::new());
        std::thread::scope(|sc| {
            for _ in 0..jobs.min(todo.len()) {
                sc.spawn(|| loop {
                    let i = next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    let Some(f) = todo.get(i) else { break };
                    let r = run_file_hang(f, timeout, h);
                    results.lock().unwrap().push((f.file_name().unwrap().to_string_lossy().into_owned(), serde_json::to_value(&r).unwrap()));
                });
            }
        });
        for (k, v) in results.into_inner().unwrap() {
            cache.insert(k, v);
        }
    }
    let mut buckets: BTreeMap<String, Bucket> = BTreeMap::new();
    for f in files {
        let key = f.file_name().unwrap().to_string_lossy().into_owned();
        let rep: serde_json::Value = cache.get(&key).cloned().unwrap_or(serde_json::Value::Null);
        if !rep["crashed"].as_bool().unwrap_or(false) {
            continue; // does not reproduce (flaky / timeout-only in fork mode)
        }
        let nodes = std::fs::read(&f).ok().and_then(|d| Program::deserialize(&d)).map(|p| p.nodes.len()).unwrap_or(0);
        let sig = rep["signature"].as_str().unwrap_or("").to_string();
        let b = buckets.entry(sig.clone()).or_insert_with(|| Bucket {
            signature: sig.clone(),
            kind: rep["kind"].as_str().unwrap_or("").into(),
            endpoint: rep["endpoint"].as_str().map(String::from),
            frames: rep["frames"].as_array().map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect()).unwrap_or_default(),
            summary: rep["summary"].as_str().unwrap_or("").into(),
            count: 0,
            example: key.clone(),
            example_nodes: usize::MAX,
            files: vec![],
            reproduced: None,
        });
        b.count += 1;
        b.files.push(key.clone());
        if nodes < b.example_nodes {
            b.example_nodes = nodes;
            b.example = key.clone();
        }
    }
    // run each bucket's example twice more: a crash that does not come back every time is flaky
    // (the result is cached with the file, under "confirm")
    let unconfirmed: Vec<String> = buckets
        .values()
        .filter(|b| b.kind != "timeout" && cache.get(&b.example).map(|r| r.get("confirm").is_none()).unwrap_or(false))
        .map(|b| b.example.clone())
        .collect();
    if !unconfirmed.is_empty() {
        let h = hang.map(|h| (h, *startup.get_or_insert_with(startup_time)));
        let next = std::sync::atomic::AtomicUsize::new(0);
        let results = std::sync::Mutex::new(Vec::new());
        let jobs = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1).min(8);
        std::thread::scope(|sc| {
            for _ in 0..jobs.min(unconfirmed.len()) {
                sc.spawn(|| loop {
                    let i = next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    let Some(k) = unconfirmed.get(i) else { break };
                    let sigs: Vec<String> =
                        (0..2).map(|_| run_file_hang(&crash_dir.join(k), timeout, h)).map(|r| if r.crashed { r.signature } else { String::new() }).collect();
                    results.lock().unwrap().push((k.clone(), sigs));
                });
            }
        });
        for (k, sigs) in results.into_inner().unwrap() {
            if let Some(serde_json::Value::Object(m)) = cache.get_mut(&k) {
                m.insert("confirm".into(), serde_json::json!(sigs));
            }
        }
    }
    for b in buckets.values_mut() {
        if let Some(c) = cache.get(&b.example).and_then(|r| r.get("confirm")).and_then(|c| c.as_array()) {
            let same = c.iter().filter(|x| x.as_str() == Some(b.signature.as_str())).count() as u32;
            b.reproduced = Some([1 + same, 1 + c.len() as u32]);
        }
    }
    let _ = std::fs::write(&cache_path, serde_json::to_vec(&cache).unwrap());
    let mut v: Vec<Bucket> = buckets.into_values().collect();
    v.sort_by(|a, b| b.count.cmp(&a.count));
    v
}

/// How a minimization went, besides the program and its final report.
pub struct MinInfo {
    /// the program crashed on some runs only: candidates got two tries each
    pub flaky: bool,
    /// stopped by the time budget (otherwise: nothing more could be removed)
    pub out_of_time: bool,
}

/// Greedy reduction keeping the same crash signature.
pub fn minimize(prog: &Program, timeout: Duration, hang: Option<Duration>, budget: Duration) -> (Program, Report, MinInfo) {
    let tmp = std::env::temp_dir().join(format!("stitch-min-{}.stp", std::process::id()));
    let _ = std::fs::write(&tmp, prog.serialize());
    // a slow program (see run_file_hang) is minimized as a timeout at the campaign's limit
    let mut timeout = timeout;
    if let Some(h) = hang {
        let startup = startup_time();
        let r = run_file_hang(&tmp, timeout, Some((h, startup)));
        if r.kind == "timeout" && Duration::from_millis(r.elapsed_ms) < timeout {
            timeout = startup + h;
        }
    }
    let test = |p: &Program| -> Report {
        let _ = std::fs::write(&tmp, p.serialize());
        run_file(&tmp, timeout)
    };
    let mut base = test(prog);
    let mut cur = prog.clone();
    // a program that crashes only sometimes (hash order, timing): look for the crash a few times,
    // then give every candidate a second chance so flakiness does not stop the reduction
    let mut flaky = false;
    if !base.crashed {
        for _ in 0..2 {
            let r = test(prog);
            if r.crashed {
                base = r;
                flaky = true;
                break;
            }
        }
    }
    if !base.crashed {
        let _ = std::fs::remove_file(&tmp);
        return (cur, base, MinInfo { flaky: false, out_of_time: false });
    }
    let attempts = if flaky { 2 } else { 1 };
    let run_n = |p: &Program, n: usize| -> Report {
        let mut r = test(p);
        for _ in 1..n {
            if r.crashed {
                break;
            }
            r = test(p);
        }
        r
    };
    let start = Instant::now();
    let same = |r: &Report| r.crashed && r.signature == base.signature;
    let mut changed = true;
    while changed && start.elapsed() < budget {
        changed = false;
        // 1. drop calls (with their dependents), last first
        let mut i = cur.nodes.len();
        while i > 0 && start.elapsed() < budget {
            i -= 1;
            if i >= cur.nodes.len() {
                continue;
            }
            let mut cand = cur.clone();
            cand.remove_with_dependents(i);
            if cand.nodes.is_empty() {
                continue;
            }
            if same(&run_n(&cand, attempts)) {
                cur = cand;
                changed = true;
            }
        }
        // 2. shrink buffers
        for n in 0..cur.nodes.len() {
            for k in 0..cur.nodes[n].params.len() {
                if start.elapsed() >= budget {
                    break;
                }
                let len = cur.nodes[n].params[k].bytes.len();
                if len <= 1 {
                    continue;
                }
                let fixed = crate::manifest::get().endpoints[cur.nodes[n].ep as usize].params[k].fixed_size().is_some();
                let mut tries: Vec<Vec<u8>> = vec![];
                let b = &cur.nodes[n].params[k].bytes;
                if fixed {
                    if b.iter().any(|&x| x != 0) {
                        let mut z = b.clone();
                        for x in z.iter_mut().skip(1) {
                            *x = 0;
                        }
                        tries.push(z);
                    }
                } else {
                    tries.push(vec![]);
                    tries.push(b[..len / 2].to_vec());
                    tries.push(b[len / 2..].to_vec());
                    tries.push(b[..len - 1].to_vec());
                }
                let mut shrunk = false;
                for t in tries {
                    let mut cand = cur.clone();
                    cand.nodes[n].params[k].bytes = t;
                    if same(&run_n(&cand, attempts)) {
                        cur = cand;
                        changed = true;
                        shrunk = true;
                        break;
                    }
                }
                // 3. delta debugging on a variable-length buffer: remove chunks of len/2, len/4,
                // ..., 1 bytes anywhere (a long string whose crash needs something in the middle)
                if !fixed && !shrunk {
                    let mut chunk = cur.nodes[n].params[k].bytes.len() / 2;
                    while chunk >= 1 && start.elapsed() < budget {
                        let mut at = 0;
                        while at < cur.nodes[n].params[k].bytes.len() && start.elapsed() < budget {
                            let b = &cur.nodes[n].params[k].bytes;
                            let end = (at + chunk).min(b.len());
                            let mut t = b[..at].to_vec();
                            t.extend_from_slice(&b[end..]);
                            let mut cand = cur.clone();
                            cand.nodes[n].params[k].bytes = t;
                            if same(&run_n(&cand, attempts)) {
                                cur = cand; // retry the same position: the next chunk moved here
                                changed = true;
                            } else {
                                at += chunk;
                            }
                        }
                        chunk /= 2;
                    }
                }
            }
        }
    }
    let out_of_time = start.elapsed() >= budget;
    let fin = run_n(&cur, if flaky { 3 } else { 1 });
    let _ = std::fs::remove_file(&tmp);
    (cur, fin, MinInfo { flaky, out_of_time })
}

#[cfg(test)]
mod tests {
    use super::parse_report;

    #[test]
    fn lean_libleanshared_buildid_and_git_dep_frames() {
        let out = "\
[stitch] #0 load(text=Str[5]\"k=#!x\")
PANIC at Kv.load Kv:60:43: index out of bounds
==123==ERROR: AddressSanitizer: ABRT on unknown address 0x000000000000
    #0 0x7f0000001000 in __pthread_kill (/lib/x86_64-linux-gnu/libc.so.6+0x969fc) (BuildId: 1111)
    #1 0x7f0000002000 in lean_panic_fn (/opt/elan/toolchains/v4/lib/lean/libleanshared.so+0x1234) (BuildId: 2222)
    #2 0x555555550100 in l_Stitch_run___lam__0 /project/.stitch/lean-build/Stitch/Stitch/Run.lean:10:5
    #3 0x555555550200 in lp_kv_Kv_load /src/Kv.lean:60:43
    #4 0x555555550300 in lp_dep_Batteries_foo /project/.stitch/lean-build/pkg/.lake/packages/batteries/Batteries/Foo.lean:12:3
    #5 0x555555550400 in lp_stitch__harness_load___boxed /project/.stitch/lean-build/pkg/.lake/build/ir/Stubs.c:25:1
";
        let rep = parse_report(out, true, false);
        assert_eq!(rep.kind, "panic: index out of bounds");
        assert_eq!(
            rep.frames,
            vec![
                "lp_kv_Kv_load Kv.lean:60:43",
                "lp_dep_Batteries_foo Foo.lean:12:3",
                "load (stub)",
            ]
        );
    }

    #[test]
    fn lean_array_index_panic() {
        let out = "\
Error: index out of bounds
backtrace:
/project/.stitch/build/app/worker(boom+0x6e8) [0xc2df721664dc]
==9==ERROR: AddressSanitizer: ABRT on unknown address 0x000000000009
    #0 0xe0476f0374b8  (/lib/aarch64-linux-gnu/libc.so.6+0x874b8) (BuildId: 3333)
    #1 0x555555550400 in lp_stitch__harness_boom___redArg /project/.stitch/lean-build/pkg/.lake/build/ir/Stubs.c:25:1
";
        let rep = parse_report(out, true, false);
        assert_eq!(rep.kind, "panic: index out of bounds");
        assert_eq!(rep.frames, vec!["boom (stub)"]);
    }
}
