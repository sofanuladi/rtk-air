//! Translates a raw shell command into its RTK-optimized equivalent.

use super::permissions::{check_command, PermissionVerdict};
use crate::core::toml_filter;
use crate::discover::registry;
use std::io::Write;

/// Run the `rtk rewrite` command.
///
/// Prints the RTK-rewritten command to stdout and exits with a code that tells
/// the caller how to handle permissions:
///
/// | Exit | Stdout   | Meaning                                                      |
/// |------|----------|--------------------------------------------------------------|
/// | 0    | rewritten| Rewrite allowed — hook may auto-allow the rewritten command. |
/// | 1    | (none)   | No RTK equivalent — hook passes through unchanged.           |
/// | 2    | (none)   | Deny rule matched — hook defers to Claude Code native deny.  |
/// | 3    | rewritten| Ask rule matched — hook rewrites but lets Claude Code prompt.|
pub fn run(cmd: &str) -> anyhow::Result<()> {
    let excluded = crate::core::config::Config::load()
        .map(|c| c.hooks.exclude_commands)
        .unwrap_or_default();

    // SECURITY: check deny/ask BEFORE rewrite so non-RTK commands are also covered.
    let verdict = check_command(cmd);

    if verdict == PermissionVerdict::Deny {
        std::process::exit(2);
    }

    match registry::rewrite_command(cmd, &excluded) {
        Some(rewritten) => match verdict {
            PermissionVerdict::Allow => {
                print!("{}", rewritten);
                let _ = std::io::stdout().flush();
                Ok(())
            }
            PermissionVerdict::Ask | PermissionVerdict::Default => {
                print!("{}", rewritten);
                let _ = std::io::stdout().flush();
                std::process::exit(3);
            }
            PermissionVerdict::Deny => unreachable!(),
        },
        None => {
            // Fallback: check user TOML filters (project-local and global).
            if toml_filter::find_matching_filter(cmd).is_some() {
                let rewritten = format!("rtk {}", cmd);
                match verdict {
                    PermissionVerdict::Allow => {
                        print!("{}", rewritten);
                        let _ = std::io::stdout().flush();
                        return Ok(());
                    }
                    PermissionVerdict::Ask => {
                        print!("{}", rewritten);
                        let _ = std::io::stdout().flush();
                        std::process::exit(3);
                    }
                    PermissionVerdict::Deny => unreachable!(),
                }
            }
            // No RTK equivalent (built-in or TOML). Exit 1 = passthrough.
            std::process::exit(1);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_run_supported_command_succeeds() {
        assert!(registry::rewrite_command("git status", &[]).is_some());
    }

    #[test]
    fn test_run_unsupported_returns_none() {
        assert!(registry::rewrite_command("htop", &[]).is_none());
    }

    #[test]
    fn test_run_already_rtk_returns_some() {
        assert_eq!(
            registry::rewrite_command("rtk git status", &[]),
            Some("rtk git status".into())
        );
    }

    #[test]
    fn test_toml_only_command_has_filter() {
        // ssh has a built-in TOML filter but no Rust registry entry
        assert!(registry::rewrite_command("ssh root@host ls", &[]).is_none());
        assert!(toml_filter::find_matching_filter("ssh root@host ls").is_some());
    }

    #[test]
    fn test_no_filter_anywhere() {
        // htop has neither a Rust registry entry nor a TOML filter
        assert!(registry::rewrite_command("htop", &[]).is_none());
        assert!(toml_filter::find_matching_filter("htop").is_none());
    }

    #[test]
    fn test_registry_takes_priority_over_toml() {
        // git has both a Rust registry entry and TOML filters;
        // registry::rewrite_command returns Some, so the TOML fallback
        // is never reached in the run() function.
        assert!(registry::rewrite_command("git status", &[]).is_some());
    }
}
