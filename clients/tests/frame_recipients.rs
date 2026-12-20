// Shared integration contract, executed against each real preview binary.
// All settings live under a disposable profile. Never open a desktop or brain.
use std::fs;
use std::process::Command;

#[test]
fn standalone_screen_recipient_commands() {
    let home = std::env::temp_dir().join(format!("canopy-recipient-cli-{}", std::process::id()));
    fs::create_dir(&home).unwrap();
    let run = |args: &[&str], success: bool| {
        let result = Command::new(CLIENT)
            .args(args)
            .env("HOME", &home)
            .env("USERPROFILE", &home)
            .output()
            .unwrap();
        assert_eq!(result.status.code(), Some(if success { 0 } else { 2 }));
        let out = String::from_utf8(result.stdout).unwrap();
        let err = String::from_utf8(result.stderr).unwrap();
        assert!(!out.contains("fixture-secret") && !err.contains("fixture-secret"));
        out
    };

    let flag = "--frame-recipients";
    let dir = home.join(".canopy-frame-recipients");
    let initial = run(&[flag, "list"], true);
    assert!(initial.contains("OpenAI (openai)  not granted"));
    assert!(initial.contains("Google Gemini") && initial.contains("Anthropic"));
    assert!(initial.contains("No connection or capture"));
    run(&[flag, "grant", "../fixture-secret"], false);
    run(&[flag, "grant", "openai:fixture-secret"], false);
    run(&[flag, "grant", "openai", "gemini"], false);
    run(&[flag, "grant", "openai", "--self-test"], false);
    run(&["--brain", "ws://127.0.0.1:8765", flag, "grant", "openai"], false);
    run(&[flag, "grant"], false);
    assert!(!dir.exists());

    assert!(run(&[flag, "grant", "openai"], true).contains("OpenAI"));
    run(&[flag, "grant", "openai"], true);
    assert_eq!(fs::read_dir(&dir).unwrap().count(), 1);
    assert_eq!(fs::read_to_string(dir.join("openai")).unwrap(), "canopy-frame-recipient-v1 openai\n");
    let listed = run(&[flag, "list"], true);
    assert!(listed.contains("OpenAI (openai)  granted"));
    assert!(listed.contains("Anthropic (anthropic)  not granted"));
    run(&[flag, "revoke", "openai"], true);
    assert_eq!(run(&[flag, "list"], true), initial);
    fs::remove_dir_all(home).unwrap();
}
