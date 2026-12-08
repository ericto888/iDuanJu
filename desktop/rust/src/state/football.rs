use crate::models::PluginType;
use crate::plugin_runtime::invoke_idj1;
use serde_json::{json, Value};

use super::CoreEngine;

const FOOTBALL_PLUGIN_ID: &str = "com.eric.idj.footballlive";
const REQUIRED_FOOTBALL_CAPABILITIES: &[&str] = &[
    "getMatches",
    "matchEvent",
    "getChannels",
    "resolve",
    "getStatus",
];

impl CoreEngine {
    pub(super) async fn football_plugin_call(
        &self,
        method: &str,
        params: Value,
    ) -> Result<Value, (String, String)> {
        let plugin_id = params
            .get("pluginId")
            .and_then(Value::as_str)
            .filter(|v| !v.trim().is_empty())
            .unwrap_or(FOOTBALL_PLUGIN_ID)
            .trim()
            .to_string();

        let (plugin, script, storage_dir) = self.load_plugin_bundle(&plugin_id)?;
        if plugin.manifest.kind != PluginType::Live {
            return Err(("E_INVALID".into(), "指定插件不是 live 类型".into()));
        }
        if !plugin.enabled {
            return Err(("E_DISABLED".into(), "赛事直播插件已停用".into()));
        }

        let capabilities = &plugin.manifest.capabilities;
        for required in REQUIRED_FOOTBALL_CAPABILITIES {
            if !capabilities.iter().any(|cap| cap.as_str() == *required) {
                return Err((
                    "E_MANIFEST".into(),
                    format!("赛事直播插件缺少必需能力 {}", required),
                ));
            }
        }
        if !capabilities.iter().any(|cap| cap.as_str() == method) {
            return Err((
                "E_UNSUPPORTED".into(),
                format!("赛事直播插件未声明能力 {}", method),
            ));
        }

        let mut arg = match params {
            Value::Object(map) => Value::Object(map),
            _ => return Err(("E_PARSE".into(), "赛事插件参数必须是 JSON 对象".into())),
        };
        let map = arg.as_object_mut().expect("object checked above");
        map.remove("pluginId");
        map.insert("protocol".into(), json!(1));

        invoke_idj1(
            plugin,
            script,
            storage_dir,
            method.to_string(),
            arg,
            self.log_sink(),
        )
        .await
    }

    pub(super) async fn football_plugin_status(&self) -> Result<Value, (String, String)> {
        self.football_plugin_call("getStatus", json!({})).await
    }
}


#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn football_rpc_uses_the_existing_idj1_sandbox() {
        let temp = std::env::temp_dir().join(format!(
            "idj_football_rpc_{}",
            uuid::Uuid::new_v4().simple()
        ));
        let engine = CoreEngine::init(temp.clone()).expect("initialize desktop core");
        let archive = json!({
            "manifest": {
                "schema": 1,
                "id": FOOTBALL_PLUGIN_ID,
                "name": "赛事测试插件",
                "version": "1.0.0",
                "author": { "name": "QA" },
                "type": "live",
                "minAppVersion": "1.0",
                "entry": "main.js",
                "permissions": { "http": ["example.com"] },
                "capabilities": [
                    "getMatches", "matchEvent", "getChannels", "resolve", "getStatus",
                    "getLeagueCatalog", "localizeTeams"
                ]
            },
            "files": {
                "main.js": r#"
                    export default {
                      async getStatus({ protocol }) { return { ready: protocol === 1 }; },
                      async getMatches({ protocol, date }) { return { protocol, date, matches: [] }; },
                      matchEvent({ protocol }) { return { protocol, matched: true }; },
                      async getChannels({ protocol }) { return { protocol, channels: [] }; },
                      async resolve({ protocol }) { return { protocol, streams: [] }; },
                      getLeagueCatalog({ protocol }) { return { protocol, leagues: [] }; },
                      localizeTeams({ protocol, teams }) { return { protocol, teams: teams || [] }; }
                    };
                "#
            }
        });

        let installed = engine.invoke(
            "plugin.install_text",
            json!({ "text": archive.to_string() })
        );
        assert!(installed.ok, "football plugin install failed: {:?}", installed.error);

        let status = engine.invoke("football.plugin_status", json!({}));
        assert!(status.ok, "football status RPC failed: {:?}", status.error);
        assert_eq!(status.data.unwrap()["ready"], true);

        let matches = engine.invoke(
            "football.plugin_matches",
            json!({ "date": "2026-12-08" })
        );
        assert!(matches.ok, "football matches RPC failed: {:?}", matches.error);
        let data = matches.data.unwrap();
        assert_eq!(data["protocol"], 1);
        assert_eq!(data["date"], "2026-12-08");
        assert_eq!(data["matches"].as_array().unwrap().len(), 0);

        let event = engine.invoke("football.match_event", json!({}));
        assert!(event.ok, "football event RPC failed: {:?}", event.error);
        assert_eq!(event.data.unwrap()["matched"], true);

        let _ = std::fs::remove_dir_all(temp);
    }
}
