// Imports only `example:app/kv`, which the host application implements.
wit_bindgen::generate!({ world: "app" });

use example::app::kv;

struct App;

impl Guest for App {
    fn run(key: String) -> String {
        let previous = kv::get(&key);
        kv::put(&key, "seen");
        match previous {
            Some(value) => format!("{key}={value}"),
            None => format!("{key}=none"),
        }
    }
}

export!(App);
