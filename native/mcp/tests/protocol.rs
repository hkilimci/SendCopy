//! The program itself, with a stand-in for the app.
use serde_json::{json, Value};
use std::{io::{BufRead, BufReader, Write}, path::Path, process::{Child, ChildStdin, ChildStdout, Command, Stdio}};
#[cfg(unix)]
use std::{os::unix::net::UnixListener, sync::{Arc, Mutex}};

/// Answers like the app and keeps the questions.
#[cfg(unix)]
fn app(socket: &Path, answer: impl Fn(&Value) -> Value + Send + 'static) -> Arc<Mutex<Vec<Value>>> {
    let (listener, asked) = (UnixListener::bind(socket).unwrap(), Arc::new(Mutex::new(Vec::new())));
    let questions = asked.clone();
    std::thread::spawn(move || for stream in listener.incoming() {
        let mut stream = stream.unwrap();
        let mut line = String::new();
        BufReader::new(stream.try_clone().unwrap()).read_line(&mut line).unwrap();
        let question: Value = serde_json::from_str(&line).unwrap();
        let answer = answer(&question);
        questions.lock().unwrap().push(question);
        writeln!(stream, "{answer}").unwrap();
    });
    asked
}

struct Agent { child: Child, input: ChildStdin, output: BufReader<ChildStdout>, last: u64 }

impl Agent {
    fn start(socket: &Path) -> Self {
        let mut command = Command::new(env!("CARGO_BIN_EXE_sendcopy-mcp"));
        #[cfg(unix)]
        command.env("SENDCOPY_AGENT_SOCKET", socket);
        #[cfg(windows)]
        command.env("SENDCOPY_DATA", socket.parent().unwrap());
        let mut child = command.stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap();
        let (input, output) = (child.stdin.take().unwrap(), BufReader::new(child.stdout.take().unwrap()));
        Self { child, input, output, last: 0 }
    }

    fn send(&mut self, line: &str) { writeln!(self.input, "{line}").unwrap(); }

    fn read(&mut self) -> Value {
        let mut line = String::new();
        self.output.read_line(&mut line).unwrap();
        serde_json::from_str(&line).unwrap()
    }

    fn ask(&mut self, method: &str, params: Value) -> Value {
        self.last += 1;
        self.send(&json!({"jsonrpc": "2.0", "id": self.last, "method": method, "params": params}).to_string());
        let answer = self.read();
        assert_eq!(answer["id"], self.last);
        answer
    }

    /// The text of the answer, and whether it is a problem.
    fn call(&mut self, tool: &str, arguments: Value) -> (String, bool) {
        let answer = self.ask("tools/call", json!({"name": tool, "arguments": arguments}));
        (answer["result"]["content"][0]["text"].as_str().unwrap_or_else(|| panic!("{answer}")).into(), answer["result"]["isError"] == true)
    }
}

impl Drop for Agent {
    fn drop(&mut self) { let _ = self.child.kill(); let _ = self.child.wait(); }
}

#[cfg(unix)]
#[test]
fn the_app_does_what_the_agent_asks() {
    let folder = tempfile::tempdir().unwrap();
    let socket = folder.path().join("s");
    let polls = Mutex::new(0);
    let asked = app(&socket, move |question| {
        let transfer = |state: &str, note: Value| json!({"ok": true, "value": {"id": "t1", "title": "report.pdf", "device": "Phone", "state": state, "percent": 40, "note": note}});
        match question["op"].as_str().unwrap() {
            "devices" => json!({"ok": true, "value": [{"id": "p", "name": "Phone", "platform": "ios", "online": true}, {"id": "m", "name": "Mac", "platform": "macos", "online": false}]}),
            "send_text" => json!({"ok": true, "value": {"sent": ["Phone"], "problems": []}}),
            "create_code" => json!({"ok": true, "value": {"code": "123456", "seconds": 60}}),
            "send_file" if question["path"] == "/closed/file" => json!({"ok": false, "message": "Not allowed."}),
            "send_file" => transfer("running", Value::Null),
            "transfer" if question["id"] == "t2" => transfer("stopped", json!("The file changed.")),
            "transfer" => { let mut polls = polls.lock().unwrap(); *polls += 1; transfer(if *polls < 2 { "running" } else { "done" }, Value::Null) }
            other => panic!("{other}"),
        }
    });
    let mut agent = Agent::start(&socket);
    assert_eq!(serde_json::from_str::<Value>(&agent.call("list_devices", json!({})).0).unwrap()[1]["name"], "Mac");
    assert_eq!(agent.call("send_text", json!({"text": "hi", "device": "phone"})), ("Sent to Phone.".into(), false));
    assert_eq!(asked.lock().unwrap().last().unwrap(), &json!({"op": "send_text", "text": "hi", "device": "p"}));
    assert_eq!(agent.call("send_text", json!({"text": "hi"})), ("Sent to Phone.".into(), false));
    assert!(asked.lock().unwrap().last().unwrap()["device"].is_null());
    assert!(agent.call("create_one_time_code", json!({"text": "x"})).0.contains("123456"));
    // It waits until the file is there.
    assert_eq!(agent.call("send_file", json!({"path": "/open/report.pdf", "device": "Phone"})), ("Phone received report.pdf.".into(), false));
    let (text, failed) = agent.call("transfer_status", json!({"transfer_id": "t2"}));
    assert!(failed && text.contains("The file changed."), "{text}");
    // Nothing is sent for these.
    let before = asked.lock().unwrap().iter().filter(|question| question["op"] != "devices").count();
    for (tool, arguments) in [("send_text", json!({"text": ""})), ("send_text", json!({"text": "x", "device": "Mac"})), ("send_file", json!({"path": "/open/a", "device": "Tablet"})), ("send_file", json!({"device": "Phone"}))] {
        assert!(agent.call(tool, arguments.clone()).1, "{tool} {arguments}");
    }
    assert_eq!(asked.lock().unwrap().iter().filter(|question| question["op"] != "devices").count(), before);
    assert_eq!(agent.call("send_file", json!({"path": "/closed/file", "device": "Phone"})), ("Not allowed.".into(), true));
}

#[test]
fn the_protocol_answers_every_request_once() {
    let folder = tempfile::tempdir().unwrap();
    // The app is closed.
    let mut agent = Agent::start(&folder.path().join("s"));
    agent.send("no json");
    assert_eq!(agent.read()["error"]["code"], -32700);
    let hello = agent.ask("initialize", json!({"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}}));
    assert_eq!((&hello["result"]["protocolVersion"], &hello["result"]["serverInfo"]["name"]), (&json!("2025-06-18"), &json!("sendcopy")));
    agent.send(r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#);
    assert_eq!(agent.ask("initialize", json!({"protocolVersion": "1999-01-01"}))["result"]["protocolVersion"], "2025-11-25");
    assert_eq!(agent.ask("ping", json!({}))["result"], json!({}));
    assert_eq!(agent.ask("resources/list", json!({}))["error"]["code"], -32601);
    assert_eq!(agent.ask("tools/list", json!({}))["result"]["tools"].as_array().unwrap().len(), 5);
    assert_eq!(agent.ask("tools/call", json!({"name": "delete_file"}))["error"]["code"], -32602);
    let (text, failed) = agent.call("list_devices", json!({}));
    assert!(failed && text.contains("open the SendCopy app"), "{text}");
}
