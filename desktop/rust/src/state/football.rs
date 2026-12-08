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
