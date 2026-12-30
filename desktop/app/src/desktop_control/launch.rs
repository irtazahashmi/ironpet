//! What the voice agent may open on Windows, and the scripts that open it. The checks are pure, so they run on any system. The name or
//! address reaches PowerShell only through an environment variable, never inside the script text, so no character in it is code.

/// Programs that give a shell or run script text. The agent opens apps, not a command line.
const SHELLS: &[&str] = &["cmd", "powershell", "pwsh", "powershell_ise", "wscript", "cscript", "mshta", "conhost", "regsvr32", "rundll32", "wt", "bash", "wsl", "msiexec", "reg", "regedit", "taskkill", "schtasks", "net", "netsh", "certutil", "bitsadmin", "sc"];

/// Extensions that Start-Process would run as a script or installer through PATHEXT.
const SCRIPT_EXTENSIONS: &[&str] = &["bat", "cmd", "vbs", "vbe", "js", "jse", "hta", "wsf", "wsh", "ps1", "msi", "lnk", "com", "scr", "cpl", "reg", "msc"];

/// The environment variables the scripts read.
pub const APP_VAR: &str = "IRONPET_APP";
pub const URL_VAR: &str = "IRONPET_URL";
pub const BROWSER_VAR: &str = "IRONPET_BROWSER";

/// Opens the Start menu app whose name matches (the whole name first, else a part of it), else the program the name finds through the
/// registered App Paths. Exit code 0 when something opened.
pub const OPEN_APP_SCRIPT: &str = "$ErrorActionPreference='Stop'; $n=$env:IRONPET_APP; \
$a=Get-StartApps | Where-Object { $_.Name -eq $n } | Select-Object -First 1; \
if(-not $a){ $a=Get-StartApps | Where-Object { $_.Name -like ('*'+$n+'*') } | Select-Object -First 1 }; \
if($a){ Start-Process ('shell:AppsFolder\\'+$a.AppID); exit 0 }; \
try { Start-Process -FilePath $n; exit 0 } catch { exit 1 }";

/// Opens the address in the default browser.
pub const OPEN_URL_SCRIPT: &str = "$ErrorActionPreference='Stop'; Start-Process -FilePath $env:IRONPET_URL";

/// Opens the address in the program that the registered App Paths find for the browser's name (`msedge`, `chrome`, `firefox`).
pub const OPEN_URL_IN_SCRIPT: &str = "$ErrorActionPreference='Stop'; Start-Process -FilePath $env:IRONPET_BROWSER -ArgumentList $env:IRONPET_URL";

fn plain(name: &str) -> bool {
    !name.is_empty()
        && name.chars().count() <= 100
        && !name.starts_with('-')
        && !name.chars().any(|c| c.is_control() || matches!(c, '\\' | '/' | ':' | '*' | '?' | '[' | ']' | '"' | '\'' | '`' | '$' | '|' | '&' | ';' | '<' | '>' | '%'))
}

/// The app name as it goes to the script, or the sentence the agent reads when the name is refused.
pub fn app_name(raw: &str) -> Result<String, &'static str> {
    let name = raw.trim();
    if !plain(name) {
        return Err("That is not an app name.");
    }
    let stem = name.to_lowercase();
    let stem = stem.strip_suffix(".exe").unwrap_or(&stem);
    if SHELLS.contains(&stem) {
        return Err("ironpet opens apps, not a command line.");
    }
    if let Some((_, ext)) = stem.rsplit_once('.') {
        if SCRIPT_EXTENSIONS.contains(&ext) {
            return Err("ironpet opens apps, not a command line.");
        }
    }
    Ok(name.to_string())
}

/// The program name of a browser as the user says it ("Google Chrome", "Microsoft Edge"), which App Paths know as `chrome` and `msedge`.
/// A name that matches none goes through as it is.
pub fn browser_name(raw: &str) -> Result<String, &'static str> {
    let name = app_name(raw).map_err(|_| "That is not a browser name.")?;
    let lower = name.to_lowercase();
    for (word, program) in [("edge", "msedge"), ("chrome", "chrome"), ("firefox", "firefox"), ("brave", "brave"), ("opera", "opera"), ("vivaldi", "vivaldi")] {
        if lower.contains(word) {
            return Ok(program.to_string());
        }
    }
    Ok(name)
}

/// Whether the text is a web address (or a mail link) that may be opened.
pub fn address_ok(url: &str) -> bool {
    let lower = url.trim().to_ascii_lowercase();
    (lower.starts_with("https://") || lower.starts_with("http://") || lower.starts_with("mailto:")) && !url.chars().any(|c| c.is_control() || c.is_whitespace()) && url.len() <= 4096
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_plain_app_name_passes_and_a_path_a_switch_or_a_shell_does_not() {
        assert_eq!(app_name("  Calendar "), Ok("Calendar".to_string()));
        assert_eq!(app_name("Visual Studio Code"), Ok("Visual Studio Code".to_string()));
        assert_eq!(app_name("notepad.exe"), Ok("notepad.exe".to_string()));
        for bad in ["", "-Command x", "C:\\Windows\\x.exe", "..\\x", "a/b", "x; y", "a|b", "a$b", "a`b", "*", "a\nb", "%PATH%"] {
            assert!(app_name(bad).is_err(), "{bad:?}");
        }
        for shell in ["cmd", "CMD.EXE", "x.bat", "Run.HTA", "msiexec", "reg.exe", "powershell", "PowerShell.exe", "pwsh", "wscript", "mshta", "wsl"] {
            assert_eq!(app_name(shell), Err("ironpet opens apps, not a command line."), "{shell}");
        }
        assert_eq!(browser_name("a|b"), Err("That is not a browser name."));
        assert_eq!(browser_name("Google Chrome"), Ok("chrome".to_string()));
        assert_eq!(browser_name("Microsoft Edge"), Ok("msedge".to_string()));
        assert_eq!(browser_name("Firefox"), Ok("firefox".to_string()));
        assert_eq!(browser_name("Some Browser"), Ok("Some Browser".to_string()));
    }

    #[test]
    fn only_a_web_or_mail_address_opens() {
        assert!(address_ok("https://example.com/a?b=c&d=e"));
        assert!(address_ok("HTTP://example.com"));
        assert!(address_ok("mailto:someone@example.com"));
        for bad in ["file:///C:/x", "javascript:alert(1)", "ms-settings:privacy", "example.com", "https://a\nb", "https://a.com --user-data-dir=x", "calc.exe"] {
            assert!(!address_ok(bad), "{bad:?}");
        }
    }

    #[test]
    fn the_scripts_read_the_name_from_the_environment_and_hold_no_interpolation() {
        for script in [OPEN_APP_SCRIPT, OPEN_URL_SCRIPT, OPEN_URL_IN_SCRIPT] {
            assert!(!script.contains("{}") && !script.contains("{0}"));
        }
        assert!(OPEN_APP_SCRIPT.contains(&format!("$env:{APP_VAR}")));
        assert!(OPEN_URL_SCRIPT.contains(&format!("$env:{URL_VAR}")));
        assert!(OPEN_URL_IN_SCRIPT.contains(&format!("$env:{BROWSER_VAR}")) && OPEN_URL_IN_SCRIPT.contains(&format!("$env:{URL_VAR}")));
    }
}
