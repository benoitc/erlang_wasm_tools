// Built for wasm32-unknown-unknown and wrapped with `wasm-tools component new`:
// a component that imports nothing.
wit_bindgen::generate!({ world: "transform" });

struct Transform;

impl Guest for Transform {
    fn normalize(p: Person) -> Result<Person, ValidationError> {
        let name = p.name.trim().to_string();
        if name.is_empty() {
            return Err(ValidationError::EmptyName);
        }
        if p.age > 150 {
            return Err(ValidationError::TooOld(p.age));
        }
        let email = match p.email {
            Some(e) => {
                let e = e.trim().to_lowercase();
                if !e.contains('@') {
                    return Err(ValidationError::BadEmail(e));
                }
                Some(e)
            }
            None => None,
        };
        let mut tags: Vec<String> = p
            .tags
            .into_iter()
            .map(|t| t.trim().to_lowercase())
            .filter(|t| !t.is_empty())
            .collect();
        tags.sort();
        tags.dedup();
        Ok(Person { name, age: p.age, email, tags })
    }

    fn area(s: Shape, u: Unit) -> f64 {
        let square_metres = match s {
            Shape::Circle(r) => std::f64::consts::PI * r * r,
            Shape::Rect((w, h)) => w * h,
            Shape::Point => 0.0,
        };
        match u {
            Unit::Metric => square_metres,
            Unit::Imperial => square_metres * 10.763_910_416_709_722,
        }
    }

    fn summarize(values: Vec<f64>) -> Summary {
        let min = values.iter().copied().reduce(f64::min);
        let max = values.iter().copied().reduce(f64::max);
        Summary {
            count: values.len() as u32,
            sum: values.iter().sum(),
            min,
            max,
        }
    }

    fn checksum(data: Vec<u8>) -> u64 {
        let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
        for byte in data {
            hash ^= u64::from(byte);
            hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
        }
        hash
    }

    fn grant(current: Perms, extra: Perms) -> Perms {
        current | extra
    }

    fn split(input: String, sep: char) -> Vec<String> {
        input.split(sep).map(String::from).collect()
    }

    fn reinterpret(v: i64) -> u64 {
        v as u64
    }

    fn swap(t: (u32, String, bool)) -> (bool, String, u32) {
        (t.2, t.1, t.0)
    }
}

export!(Transform);
