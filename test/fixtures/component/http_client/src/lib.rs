// Built for wasm32-wasip2. The `wasi` crate brings the wasi:http imports; the
// world only declares the export. A refused request comes back as an `err`
// string naming the wasi:http error code, so a test can see the denial.
wit_bindgen::generate!({ world: "client" });

use wasi::http::outgoing_handler;
use wasi::http::types::{Fields, Method, OutgoingRequest, Scheme};

struct Client;

fn fail<E: std::fmt::Debug>(what: &str) -> impl FnOnce(E) -> String + '_ {
    move |e| format!("{what}: {e:?}")
}

impl Guest for Client {
    fn fetch(url: String) -> Result<Response, String> {
        let (scheme, rest) = if let Some(rest) = url.strip_prefix("https://") {
            (Scheme::Https, rest)
        } else if let Some(rest) = url.strip_prefix("http://") {
            (Scheme::Http, rest)
        } else {
            return Err("unsupported scheme".to_string());
        };
        let (authority, path) = match rest.find('/') {
            Some(i) => (&rest[..i], &rest[i..]),
            None => (rest, "/"),
        };

        let req = OutgoingRequest::new(Fields::new());
        req.set_method(&Method::Get).map_err(fail("method"))?;
        req.set_scheme(Some(&scheme)).map_err(fail("scheme"))?;
        req.set_authority(Some(authority)).map_err(fail("authority"))?;
        req.set_path_with_query(Some(path)).map_err(fail("path"))?;

        let pending = outgoing_handler::handle(req, None).map_err(fail("handle"))?;
        pending.subscribe().block();
        let resp = match pending.get() {
            Some(Ok(Ok(resp))) => resp,
            Some(Ok(Err(code))) => return Err(format!("{code:?}")),
            Some(Err(())) => return Err("response already taken".to_string()),
            None => return Err("no response".to_string()),
        };

        let status = resp.status();
        let body = resp.consume().map_err(fail("body"))?;
        let stream = body.stream().map_err(fail("stream"))?;
        let mut bytes = Vec::new();
        loop {
            match stream.blocking_read(65536) {
                Ok(chunk) if chunk.is_empty() => break,
                Ok(chunk) => bytes.extend_from_slice(&chunk),
                Err(_) => break,
            }
        }
        drop(stream);
        Ok(Response {
            status,
            body: String::from_utf8_lossy(&bytes).into_owned(),
        })
    }
}

export!(Client);
