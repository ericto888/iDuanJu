use futures_util::StreamExt;
use serde_json::{json, Value};
use std::collections::HashSet;
use std::path::PathBuf;
use std::time::Duration;
use url::Url;

use super::CoreEngine;

const ESPN_HOSTS: &[&str] = &["https://site.api.espn.com", "https://site.web.api.espn.com"];

fn valid_league_slug(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 32
        && value.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_'))
}

fn valid_event_id(value: &str) -> bool {
    !value.is_empty() && value.len() <= 24 && value.bytes().all(|b| b.is_ascii_digit())
}

fn normalize_date(value: &str) -> Result<String, (String, String)> {
    let trimmed = value.trim();
    let parsed = if trimmed.len() == 10 {
        chrono::NaiveDate::parse_from_str(trimmed, "%Y-%m-%d")
    } else if trimmed.len() == 8 {
        chrono::NaiveDate::parse_from_str(trimmed, "%Y%m%d")
    } else {
        return Err(("E_PARSE".into(), "赛事日期必须是 YYYY-MM-DD 或 YYYYMMDD".into()));
    }
    .map_err(|_| ("E_PARSE".into(), "赛事日期无效".into()))?;
    Ok(parsed.format("%Y%m%d").to_string())
}

impl CoreEngine {
    pub(super) async fn football_espn_scoreboards(
        &self,
        params: Value,
    ) -> Result<Value, (String, String)> {
        let raw_slugs = params
            .get("leagueSlugs")
            .and_then(Value::as_array)
            .ok_or(("E_PARSE".into(), "leagueSlugs 必须是数组".into()))?;
        let mut seen = HashSet::new();
        let slugs: Vec<String> = raw_slugs
            .iter()
            .filter_map(Value::as_str)
            .map(str::trim)
            .filter(|slug| valid_league_slug(slug) && seen.insert((*slug).to_string()))
            .map(str::to_string)
            .collect();
        if slugs.is_empty() {
            return Err(("E_INVALID".into(), "没有有效的 ESPN 联赛标识".into()));
        }

        let date = params
            .get("date")
            .and_then(Value::as_str)
            .filter(|v| !v.trim().is_empty())
            .map(normalize_date)
            .transpose()?;

        let first = self.fetch_scoreboard_batch(&slugs, date.as_deref()).await;
        let failed: Vec<String> = first
            .iter()
            .filter(|(_, result)| result.is_err())
            .map(|(slug, _)| slug.clone())
            .collect();
        let mut latest = first;
        if !failed.is_empty() {
            tokio::time::sleep(Duration::from_millis(600)).await;
            let retried = self.fetch_scoreboard_batch(&failed, date.as_deref()).await;
            for (slug, result) in retried {
                if let Some(entry) = latest.iter_mut().find(|(existing, _)| existing == &slug) {
                    *entry = (slug, result);
                }
            }
        }

        let cache_dir = self.football_cache_dir().join("scoreboards");
        let mut items = Vec::with_capacity(latest.len());
        let mut successful = 0usize;
        for (slug, result) in latest {
            let cache_path = cache_dir.join(format!(
                "{}_{}.json",
                date.as_deref().unwrap_or("current"),
                slug
            ));
            match result {
                Ok(payload) => {
                    successful += 1;
                    if let Some(parent) = cache_path.parent() {
                        let _ = tokio::fs::create_dir_all(parent).await;
                    }
                    let temp_path = cache_path.with_extension("json.tmp");
                    if let Ok(bytes) = serde_json::to_vec(&payload) {
                        if tokio::fs::write(&temp_path, bytes).await.is_ok() {
                            // Windows rename does not replace an existing destination file.
                            #[cfg(windows)]
                            let _ = tokio::fs::remove_file(&cache_path).await;
                            let _ = tokio::fs::rename(&temp_path, &cache_path).await;
                        }
                    }
                    items.push(json!({ "leagueSlug": slug, "data": payload, "stale": false, "error": null }));
                }
                Err(error) => {
                    let cached = tokio::fs::read(&cache_path)
                        .await
                        .ok()
                        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok());
                    let stale = cached.is_some();
                    if stale {
                        successful += 1;
                    }
                    items.push(json!({
                        "leagueSlug": slug,
                        "data": cached,
                        "stale": stale,
                        "error": error
                    }));
                }
            }
        }

        if successful == 0 {
            let message = items
                .iter()
                .filter_map(|item| item.get("error").and_then(Value::as_str))
                .last()
                .unwrap_or("所有 ESPN 联赛请求均失败");
            return Err(("E_NETWORK".into(), message.to_string()));
        }

        Ok(json!({
            "date": date,
            "items": items,
            "successfulLeagueCount": successful,
            "requestedLeagueCount": slugs.len()
        }))
    }

    pub(super) async fn football_espn_detail(
        &self,
        params: Value,
        snapshot_only: bool,
    ) -> Result<Value, (String, String)> {
        let league = params.get("leagueSlug").and_then(Value::as_str).unwrap_or("").trim();
        let event = params.get("eventId").and_then(Value::as_str).unwrap_or("").trim();
        if !valid_league_slug(league) {
            return Err(("E_INVALID".into(), "ESPN 联赛标识无效".into()));
        }
        if !valid_event_id(event) {
            return Err(("E_INVALID".into(), "ESPN 比赛 ID 无效".into()));
        }
        let path = if snapshot_only {
            format!("/apis/site/v2/sports/soccer/{}/scoreboard/{}", league, event)
        } else {
            format!("/apis/site/v2/sports/soccer/{}/summary", league)
        };
        let mut query = Vec::new();
        if !snapshot_only {
            query.push(("event", event));
        }
        self.fetch_espn_json(&path, &query).await
    }

    async fn fetch_scoreboard_batch(
        &self,
        slugs: &[String],
        date: Option<&str>,
    ) -> Vec<(String, Result<Value, String>)> {
        futures_util::stream::iter(slugs.iter().cloned())
            .map(|slug| async move {
                let path = format!("/apis/site/v2/sports/soccer/{}/scoreboard", slug);
                let query = date.map(|d| vec![("dates", d)]).unwrap_or_default();
                (slug, self.fetch_espn_json(&path, &query).await.map_err(|e| e.1))
            })
            .buffer_unordered(3)
            .collect()
            .await
    }

    async fn fetch_espn_json(
        &self,
        path: &str,
        query: &[(&str, &str)],
    ) -> Result<Value, (String, String)> {
        let client = reqwest::Client::builder()
            .timeout(Duration::from_secs(12))
            .user_agent("iDuanJu/FootballLive")
            .build()
            .map_err(|e| ("E_INTERNAL".into(), e.to_string()))?;
        let mut last_error = "ESPN 请求失败".to_string();
        for host in ESPN_HOSTS {
            let mut url = Url::parse(host).map_err(|e| ("E_INTERNAL".into(), e.to_string()))?;
            url.set_path(path);
            if !query.is_empty() {
                url.query_pairs_mut().extend_pairs(query.iter().copied());
            }
            match client.get(url).header("Accept", "application/json").send().await {
                Ok(response) if response.status().is_success() => {
                    return response
                        .json::<Value>()
                        .await
                        .map_err(|e| ("E_PARSE".into(), format!("ESPN JSON 解析失败：{}", e)));
                }
                Ok(response) => last_error = format!("ESPN HTTP {}", response.status().as_u16()),
                Err(error) => last_error = format!("ESPN 网络请求失败：{}", error),
            }
        }
        Err(("E_NETWORK".into(), last_error))
    }

    fn football_cache_dir(&self) -> PathBuf {
        self.store.read().data_dir.join("football_live").join("espn")
    }
}

#[cfg(test)]
mod tests {
    use super::{normalize_date, valid_event_id, valid_league_slug};

    #[test]
    fn validates_espn_identifiers_and_local_date_input() {
        assert!(valid_league_slug("eng.1"));
        assert!(!valid_league_slug("../private"));
        assert!(valid_event_id("401234567"));
        assert!(!valid_event_id("12/34"));
        assert_eq!(normalize_date("2026-12-08").unwrap(), "20261208");
        assert!(normalize_date("2026-13-08").is_err());
        assert!(normalize_date("2026-02-31").is_err());
    }
}
