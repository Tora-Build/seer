//! Model runners. The operator's own model does the work: a CLI the operator is
//! logged in to (claude, codex), a local Ollama, or any OpenAI-compatible URL.
//! The agent never uses a key of ours. CLI runners get a clean environment (no
//! operator key password, no API keys) and an empty temp folder as their cwd.

use crate::config::RunnerConfig;
use crate::keystore::PASSWORD_ENV;
use anyhow::{Context, Result, bail};
use std::sync::Arc;
use std::time::Duration;
use tokio::io::AsyncWriteExt;
use tokio::process::Command;

/// What a runner gives back.
#[derive(Debug, Clone)]
pub struct Reply {
    pub text: String,
    pub model: String,
    pub provider: String,
}

type MockFn = dyn Fn(&str) -> String + Send + Sync;

#[derive(Clone)]
pub enum Runner {
    Cli {
        program: String,
        args: Vec<String>,
        pass_env: Vec<String>,
        timeout: Duration,
        model: String,
        provider: String,
    },
    Ollama {
        url: String,
        model: String,
        timeout: Duration,
        http: reqwest::Client,
    },
    OpenAi {
        url: String,
        model: String,
        key_env: Option<String>,
        timeout: Duration,
        http: reqwest::Client,
    },
    /// For tests: a function from prompt to reply.
    Mock(Arc<MockFn>),
}

impl std::fmt::Debug for Runner {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Runner::Cli { program, .. } => write!(f, "Cli({program})"),
            Runner::Ollama { url, .. } => write!(f, "Ollama({url})"),
            Runner::OpenAi { url, .. } => write!(f, "OpenAi({url})"),
            Runner::Mock(_) => write!(f, "Mock"),
        }
    }
}

/// Env vars that every CLI runner gets (if set). Nothing else passes.
const BASE_ENV: &[&str] = &[
    "PATH", "HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "TMPDIR", "TERM",
];

/// True for names that look like secrets. These never pass to a CLI runner.
pub fn secret_name(name: &str) -> bool {
    let n = name.to_ascii_uppercase();
    n == PASSWORD_ENV
        || n.ends_with("API_KEY")
        || n.ends_with("_TOKEN")
        || n.ends_with("_SECRET")
        || n.contains("PRIVATE_KEY")
        || n.contains("PASSWORD")
}

/// Default arguments. The prompt goes in on stdin. Tools: web search and fetch
/// only (no shell, no files). Change them in config.toml `runner.args`.
///
/// claude: `--tools` only makes the tools available. `claude -p` denies every
/// tool that needs a permission prompt, and WebSearch and WebFetch do. So
/// `--allowedTools` allows the same two. `--strict-mcp-config` keeps the user's
/// MCP servers out of the run.
///
/// codex has no default. `codex exec` runs shell commands with no approval, and
/// its read-only sandbox still reads every file of the user: the agent home, the
/// keystore and a password file. A stranger's question can steer it. Run codex
/// only as another OS user or in a sandbox with no access to the agent home, and
/// set `runner.args` yourself.
pub fn default_args(kind: &str) -> Option<Vec<String>> {
    match kind {
        "claude" => Some(
            [
                "-p",
                "--output-format",
                "text",
                "--tools",
                "WebSearch,WebFetch",
                "--allowedTools",
                "WebSearch,WebFetch",
                "--strict-mcp-config",
            ]
            .map(String::from)
            .to_vec(),
        ),
        _ => None,
    }
}

impl Runner {
    pub fn from_config(c: &RunnerConfig) -> Result<Self> {
        let timeout = Duration::from_secs(c.timeout_secs.max(10));
        let http = || reqwest::Client::builder().timeout(timeout).build();
        Ok(match c.kind.as_str() {
            "claude" | "codex" => {
                if c.api_key_env.is_some() {
                    bail!("runner.api_key_env is only for kind = \"openai\"");
                }
                for n in &c.pass_env {
                    if secret_name(n) {
                        bail!(
                            "runner.pass_env: {n} looks like a secret; it may not pass to the model CLI"
                        );
                    }
                }
                let args = match (&c.args, default_args(&c.kind)) {
                    (Some(a), _) => a.clone(),
                    (None, Some(d)) => d,
                    (None, None) => bail!(
                        "runner.kind = \"codex\" has no default runner.args: codex exec can run shell \
                         commands that read the agent home. Run it as another OS user or in a \
                         sandbox with no access to the agent home, then set runner.args"
                    ),
                };
                Runner::Cli {
                    program: c.program.clone().unwrap_or_else(|| c.kind.clone()),
                    args,
                    pass_env: c.pass_env.clone(),
                    timeout,
                    model: if c.model.is_empty() {
                        c.kind.clone()
                    } else {
                        c.model.clone()
                    },
                    provider: c.provider.clone().unwrap_or_else(|| {
                        if c.kind == "claude" {
                            "anthropic".into()
                        } else {
                            "openai".into()
                        }
                    }),
                }
            }
            "ollama" => Runner::Ollama {
                url: c
                    .url
                    .clone()
                    .unwrap_or_else(|| "http://127.0.0.1:11434".into()),
                model: c.model.clone(),
                timeout,
                http: http()?,
            },
            "openai" => Runner::OpenAi {
                url: c
                    .url
                    .clone()
                    .context("runner.url is needed for kind = \"openai\"")?,
                model: c.model.clone(),
                key_env: c.api_key_env.clone(),
                timeout,
                http: http()?,
            },
            "mock" => Runner::Mock(Arc::new(|_| "{}".to_string())),
            k => bail!("unknown runner.kind {k:?} (claude, codex, ollama, openai, mock)"),
        })
    }

    pub fn mock(f: impl Fn(&str) -> String + Send + Sync + 'static) -> Self {
        Runner::Mock(Arc::new(f))
    }

    /// Program name for `doctor`, if this is a CLI runner.
    pub fn program(&self) -> Option<&str> {
        match self {
            Runner::Cli { program, .. } => Some(program),
            _ => None,
        }
    }

    /// Sends one prompt and returns the reply text.
    pub async fn ask(&self, prompt: &str) -> Result<Reply> {
        match self {
            Runner::Cli {
                program,
                args,
                pass_env,
                timeout,
                model,
                provider,
            } => {
                let cwd = tempfile::tempdir()?;
                let mut cmd = Command::new(program);
                cmd.args(args)
                    .current_dir(cwd.path())
                    .env_clear()
                    .stdin(std::process::Stdio::piped())
                    .stdout(std::process::Stdio::piped())
                    .stderr(std::process::Stdio::piped())
                    .kill_on_drop(true);
                for k in BASE_ENV
                    .iter()
                    .copied()
                    .chain(pass_env.iter().map(String::as_str))
                {
                    if let Ok(v) = std::env::var(k) {
                        cmd.env(k, v);
                    }
                }
                let mut child = cmd.spawn().with_context(|| format!("start {program}"))?;
                let mut stdin = child.stdin.take().context("no stdin")?;
                stdin.write_all(prompt.as_bytes()).await?;
                drop(stdin);
                let out = tokio::time::timeout(*timeout, child.wait_with_output())
                    .await
                    .with_context(|| format!("{program} took longer than {timeout:?}"))??;
                if !out.status.success() {
                    let err = String::from_utf8_lossy(&out.stderr);
                    bail!(
                        "{program} failed ({}): {}",
                        out.status,
                        err.chars().take(500).collect::<String>()
                    );
                }
                Ok(Reply {
                    text: String::from_utf8_lossy(&out.stdout).into_owned(),
                    model: model.clone(),
                    provider: provider.clone(),
                })
            }
            Runner::Ollama {
                url,
                model,
                timeout: _,
                http,
            } => {
                let body = serde_json::json!({
                    "model": model, "prompt": prompt, "stream": false,
                    "options": {"temperature": 0}
                });
                let r: serde_json::Value = http
                    .post(format!("{}/api/generate", url.trim_end_matches('/')))
                    .json(&body)
                    .send()
                    .await?
                    .error_for_status()?
                    .json()
                    .await?;
                let text = r["response"]
                    .as_str()
                    .context("ollama: no response field")?;
                Ok(Reply {
                    text: text.into(),
                    model: model.clone(),
                    provider: "ollama".into(),
                })
            }
            Runner::OpenAi {
                url,
                model,
                key_env,
                timeout: _,
                http,
            } => {
                let body = serde_json::json!({
                    "model": model, "temperature": 0,
                    "messages": [{"role": "user", "content": prompt}]
                });
                let mut req = http
                    .post(format!("{}/chat/completions", url.trim_end_matches('/')))
                    .json(&body);
                if let Some(k) = key_env {
                    let key = std::env::var(k).with_context(|| format!("env {k} is not set"))?;
                    req = req.bearer_auth(key);
                }
                let r: serde_json::Value = req.send().await?.error_for_status()?.json().await?;
                let text = r["choices"][0]["message"]["content"]
                    .as_str()
                    .context("openai: no choices[0].message.content")?;
                let host = url::Url::parse(url)
                    .ok()
                    .and_then(|u| u.host_str().map(String::from))
                    .unwrap_or_default();
                Ok(Reply {
                    text: text.into(),
                    model: model.clone(),
                    provider: host,
                })
            }
            Runner::Mock(f) => Ok(Reply {
                text: f(prompt),
                model: "mock".into(),
                provider: "local".into(),
            }),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn secrets_blocked() {
        assert!(secret_name("ANTHROPIC_API_KEY"));
        assert!(secret_name("OPENAI_API_KEY"));
        assert!(secret_name("SEER_AGENT_PASSWORD"));
        assert!(secret_name("GITHUB_TOKEN"));
        assert!(!secret_name("HTTPS_PROXY"));
        let mut c = crate::config::Config::starter().runner;
        c.pass_env = vec!["ANTHROPIC_API_KEY".into()];
        assert!(Runner::from_config(&c).is_err());
    }

    #[test]
    fn codex_needs_explicit_args() {
        let mut c = crate::config::Config::starter().runner;
        c.kind = "codex".into();
        c.args = None;
        let e = Runner::from_config(&c).unwrap_err();
        assert!(format!("{e}").contains("no default runner.args"));
        c.args = Some(vec!["exec".into(), "-".into()]);
        assert!(Runner::from_config(&c).is_ok());
        // claude keeps its safe default: web tools only, and they are allowed
        // (claude -p denies a tool that needs a permission prompt).
        let d = default_args("claude").unwrap().join(" ");
        assert!(d.contains("--tools WebSearch,WebFetch"));
        assert!(d.contains("--allowedTools WebSearch,WebFetch"));
        assert!(d.contains("--strict-mcp-config"));
        assert!(!d.contains("Bash") && !d.contains("Read"));
        // The prompt goes on stdin: no variadic flag is last with a free value after it.
        assert_eq!(
            default_args("claude").unwrap().last().unwrap(),
            "--strict-mcp-config"
        );
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn cli_gets_clean_env_and_stdin() {
        // SAFETY: test-only env change, before the child starts.
        unsafe { std::env::set_var("SEER_AGENT_PASSWORD", "hunter2") };
        let r = Runner::Cli {
            program: "/bin/sh".into(),
            args: vec!["-c".into(), "cat; echo; env; pwd".into()],
            pass_env: vec![],
            timeout: Duration::from_secs(10),
            model: "sh".into(),
            provider: "local".into(),
        };
        let out = r.ask("hello").await.unwrap().text;
        assert!(out.starts_with("hello"));
        assert!(!out.contains("hunter2"));
        assert!(!out.contains("SEER_AGENT_PASSWORD"));
    }
}
