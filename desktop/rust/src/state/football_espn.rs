use futures_util::StreamExt;
use serde_json::{json, Value};
use std::collections::HashSet;
use std::path::PathBuf;
use std::time::Duration;
use url::Url;

use super::CoreEngine;

const ESPN_HOSTS: &[&str] = &["https://site.api.espn.com", "https://site.web.api.espn.com"];

fn json_text<'a>(value: &'a Value, key: &str) -> Option<&'a str> {
    value.get(key).and_then(Value::as_str).filter(|s| !s.is_empty())
}

fn json_int(value: &Value) -> Option<i64> {
    value.as_i64().or_else(|| value.as_str().and_then(|s| s.parse().ok()))
}

fn normalize_match_state(status: &Value) -> (&'static str, &'static str) {
    let kind = status.get("type").unwrap_or(&Value::Null);
    let raw = json_text(kind, "state").unwrap_or("").to_ascii_lowercase();
    let name = format!("{} {}", json_text(kind, "name").unwrap_or(""), json_text(kind, "description").unwrap_or("")).to_ascii_lowercase();
    let period = status.get("period").and_then(Value::as_i64).unwrap_or(0);
    if name.contains("postpon") || (name.contains("delay") && period == 0) { return ("postponed", "unknown"); }
    if name.contains("cancel") { return ("cancelled", "unknown"); }
    if name.contains("suspend") || name.contains("abandon") || name.contains("delay") { return ("suspended", "unknown"); }
    if kind.get("completed").and_then(Value::as_bool) == Some(true) || raw == "post" { return ("finished", "fullTime"); }
    if raw == "pre" { return ("scheduled", "unknown"); }
    if raw == "in" {
        if name.contains("half time") || name.contains("halftime") { return ("halftime", "halftime"); }
        if name.contains("penalt") || period >= 5 { return ("penalties", "penalties"); }
        if name.contains("extra time") || period > 2 {
            return ("extraTime", if period == 3 { "extraTimeFirstHalf" } else if period == 4 { "extraTimeSecondHalf" } else { "unknown" });
        }
        return ("live", if period == 1 { "firstHalf" } else if period == 2 { "secondHalf" } else { "unknown" });
    }
    ("unknown", "unknown")
}

fn normalize_event(event: &Value, fallback_id: String) -> Value {
    let description = json_text(event.get("type").unwrap_or(&Value::Null), "text").unwrap_or("");
    let lower = description.to_ascii_lowercase();
    let period = event.pointer("/period/number").and_then(Value::as_i64);
    let period_text = json_text(event.get("period").unwrap_or(&Value::Null), "displayValue").unwrap_or("").to_ascii_lowercase();
    let shootout = event.get("shootout").and_then(Value::as_bool) == Some(true)
        || period.unwrap_or(0) >= 5 || period_text.contains("shootout") || period_text.contains("penalt") || lower.contains("shootout");
    let own_goal = event.get("ownGoal").and_then(Value::as_bool) == Some(true);
    let penalty = event.get("penaltyKick").and_then(Value::as_bool) == Some(true);
    let red = event.get("redCard").and_then(Value::as_bool) == Some(true) || lower.contains("red card");
    let yellow = event.get("yellowCard").and_then(Value::as_bool) == Some(true) || lower.contains("yellow card");
    let scoring = event.get("scoringPlay").and_then(Value::as_bool);
    let kind = if own_goal { "ownGoal" } else if shootout || penalty || lower.contains("penalty") { "penalty" }
        else if red { "redCard" } else if yellow { "yellowCard" }
        else if lower.contains("no goal") { "other" }
        else if scoring == Some(true) || lower.contains("goal") { "goal" }
        else if lower.contains("substitution") { "substitution" } else { "other" };
    let shootout_scored = if !shootout { Value::Null }
        else if ["miss", "saved", "wide", "off target", "not scored"].iter().any(|v| lower.contains(v)) { json!(false) }
        else if ["scored", "converted", "made", "penalty goal"].iter().any(|v| lower.contains(v)) { json!(true) }
        else { scoring.map(Value::Bool).unwrap_or(Value::Null) };
    let players: Vec<Value> = event.get("athletesInvolved").and_then(Value::as_array).into_iter().flatten()
        .filter_map(|a| json_text(a, "displayName").map(|s| json!(s))).collect();
    json!({
        "id": fallback_id,
        "kind": kind,
        "description": if description.is_empty() { Value::Null } else { json!(description) },
        "elapsedSeconds": event.pointer("/clock/value").and_then(Value::as_f64).map(|v| v as i64),
        "displayClock": event.pointer("/clock/displayValue").cloned().unwrap_or(Value::Null),
        "teamId": event.pointer("/team/id").cloned().unwrap_or(Value::Null),
        "playerNames": players,
        "isPenalty": penalty,
        "isOwnGoal": own_goal,
        "periodNumber": period,
        "isShootoutAttempt": shootout,
        "shootoutScored": shootout_scored
    })
}


fn normalize_detail(event_id: &str, payload: &Value) -> Value {
    let header = payload.get("header").unwrap_or(&Value::Null);
    let competition = header.pointer("/competitions/0").unwrap_or(&Value::Null);
    let mut team_statistics = Vec::new();
    if let Some(teams) = payload.pointer("/boxscore/teams").and_then(Value::as_array) {
        for team in teams {
            let team_id = json_text(team.pointer("/team").unwrap_or(&Value::Null), "id").unwrap_or("");
            if team_id.is_empty() { continue; }
            let stats: Vec<Value> = team.get("statistics").and_then(Value::as_array).into_iter().flatten()
                .filter_map(|stat| {
                    let name = json_text(stat, "displayName").or_else(|| json_text(stat, "name")).or_else(|| json_text(stat, "label"))?;
                    let value = json_text(stat, "displayValue")?;
                    Some(json!({"name":name,"abbreviation":json_text(stat,"abbreviation"),"displayValue":value}))
                }).collect();
            team_statistics.push(json!({"teamId":team_id,"statistics":stats}));
        }
    }

    let mut players: Vec<Value> = Vec::new();
    let mut player_indexes = std::collections::HashMap::<String, usize>::new();
    if let Some(groups) = payload.pointer("/boxscore/players").and_then(Value::as_array) {
        for group in groups {
            let team_id = json_text(group.pointer("/team").unwrap_or(&Value::Null), "id");
            for category in group.get("statistics").and_then(Value::as_array).into_iter().flatten() {
                let labels = category.get("labels").and_then(Value::as_array).cloned().unwrap_or_default();
                for row in category.get("athletes").and_then(Value::as_array).into_iter().flatten() {
                    let athlete = row.get("athlete").unwrap_or(&Value::Null);
                    let name = json_text(athlete, "displayName").or_else(|| json_text(athlete, "fullName"));
                    let Some(name) = name else { continue };
                    let id = json_text(athlete, "id").map(str::to_string)
                        .unwrap_or_else(|| format!("{}-{}", team_id.unwrap_or("team"), name));
                    let stats: Vec<String> = row.get("stats").and_then(Value::as_array).into_iter().flatten().enumerate()
                        .filter_map(|(i, value)| value.as_str().map(|v| {
                            let label = labels.get(i).and_then(Value::as_str);
                            label.map(|l| format!("{}: {}", l, v)).unwrap_or_else(|| v.to_string())
                        })).collect();
                    let position = json_text(athlete.pointer("/position").unwrap_or(&Value::Null), "displayName")
                        .or_else(|| json_text(athlete.pointer("/position").unwrap_or(&Value::Null), "name"));
                    let jersey = athlete.get("jersey").and_then(|v| v.as_str().map(str::to_string).or_else(|| v.as_i64().map(|n| n.to_string())));
                    let player = json!({"id":id,"name":name,"teamId":team_id,"position":position,"jersey":jersey,"statistics":stats});
                    if let Some(index) = player_indexes.get(&id).copied() {
                        if let Some(existing) = players.get_mut(index) {
                            if existing["statistics"].as_array().map(|a| a.is_empty()).unwrap_or(true) {
                                existing["statistics"] = player["statistics"].clone();
                            }
                        }
                    } else {
                        player_indexes.insert(id, players.len());
                        players.push(player);
                    }
                }
            }
        }
    }

    if let Some(rosters) = payload.get("rosters").and_then(Value::as_array) {
        for roster in rosters {
            let team_id = json_text(roster.pointer("/team").unwrap_or(&Value::Null), "id");
            let roster_rows = roster.get("roster").or_else(|| roster.get("players")).or_else(|| roster.get("athletes"))
                .and_then(Value::as_array).cloned().unwrap_or_default();
            for row in roster_rows {
                let athlete = row.get("athlete").unwrap_or(&Value::Null);
                let name = json_text(athlete, "displayName").or_else(|| json_text(athlete, "fullName"));
                let Some(name) = name else { continue };
                let id = json_text(athlete, "id").map(str::to_string)
                    .unwrap_or_else(|| format!("{}-{}", team_id.unwrap_or("team"), name));
                let position = json_text(row.pointer("/position").unwrap_or(&Value::Null), "displayName")
                    .or_else(|| json_text(row.pointer("/position").unwrap_or(&Value::Null), "name"))
                    .or_else(|| json_text(athlete.pointer("/position").unwrap_or(&Value::Null), "displayName"));
                let jersey = row.get("jersey").or_else(|| athlete.get("jersey"))
                    .and_then(|v| v.as_str().map(str::to_string).or_else(|| v.as_i64().map(|n| n.to_string())));
                let starter = row.get("starter").and_then(Value::as_bool);
                let player = json!({
                    "id":id,"name":name,"teamId":team_id,"position":position,"jersey":jersey,
                    "statistics":[],"isStarter":starter,"formationPlace":row.get("formationPlace"),
                    "subbedIn":row.get("subbedIn"),"subbedOut":row.get("subbedOut")
                });
                if let Some(index) = player_indexes.get(&id).copied() {
                    if let Some(existing) = players.get_mut(index) {
                        for key in ["teamId","position","jersey","isStarter","formationPlace","subbedIn","subbedOut"] {
                            if existing.get(key).map(Value::is_null).unwrap_or(true) && !player[key].is_null() {
                                existing[key] = player[key].clone();
                            }
                        }
                    }
                } else {
                    player_indexes.insert(id, players.len());
                    players.push(player);
                }
            }
        }
    }

    let formations: Vec<Value> = payload.get("rosters").and_then(Value::as_array).into_iter().flatten()
        .filter_map(|roster| {
            let team_id = json_text(roster.pointer("/team").unwrap_or(&Value::Null), "id")?;
            let formation = json_text(roster, "formation")?;
            Some(json!({"teamId":team_id,"formation":formation}))
        }).collect();

    let mut event_sources = Vec::new();
    for key in ["keyEvents", "plays"] {
        if let Some(items) = payload.get(key).and_then(Value::as_array) {
            event_sources.extend(items.iter().cloned());
        }
    }
    let mut seen = HashSet::new();
    let mut events = Vec::new();
    for (index, event) in event_sources.iter().enumerate() {
        let description = json_text(event, "text")
            .or_else(|| json_text(event.pointer("/type").unwrap_or(&Value::Null), "text"))
            .or_else(|| json_text(event.pointer("/type").unwrap_or(&Value::Null), "name"))
            .unwrap_or("");
        if description.is_empty() { continue; }
        let lower = description.to_ascii_lowercase();
        let id = json_text(event, "id").map(str::to_string)
            .unwrap_or_else(|| format!("{}-event-{}", event_id, index));
        if !seen.insert(id.clone()) { continue; }
        let second_yellow = lower.contains("second yellow") || lower.contains("second booking") || lower.contains("second caution");
        let own_goal = event.get("ownGoal").and_then(Value::as_bool) == Some(true) || lower.contains("own goal");
        let red = second_yellow || event.get("redCard").and_then(Value::as_bool) == Some(true) || lower.contains("red card");
        let yellow = event.get("yellowCard").and_then(Value::as_bool) == Some(true) || lower.contains("yellow card");
        let substitution = ["substitution","substituted","replaces "," replaced "].iter().any(|s| lower.contains(s));
        let penalty = event.get("penaltyKick").and_then(Value::as_bool) == Some(true) || lower.contains("penalty");
        let goal = event.get("scoringPlay").and_then(Value::as_bool) == Some(true)
            || lower == "goal" || lower.starts_with("goal -") || lower.starts_with("goal:")
            || (lower.starts_with("goal ") && !lower.starts_with("goal kick"));
        let kind = if own_goal {"ownGoal"} else if red {"redCard"} else if yellow {"yellowCard"}
            else if substitution {"substitution"} else if penalty {"penalty"} else if goal {"goal"} else {continue};
        let players_involved: Vec<String> = event.get("participants").and_then(Value::as_array).into_iter().flatten()
            .filter_map(|p| json_text(p.pointer("/athlete").unwrap_or(&Value::Null), "displayName")
                .or_else(|| json_text(p.pointer("/athlete").unwrap_or(&Value::Null), "fullName")).map(str::to_string))
            .chain(event.get("athletesInvolved").and_then(Value::as_array).into_iter().flatten()
                .filter_map(|p| json_text(p, "displayName").or_else(|| json_text(p, "fullName")).map(str::to_string)))
            .collect();
        let period = event.pointer("/period/number").and_then(Value::as_i64);
        let period_text = json_text(event.pointer("/period").unwrap_or(&Value::Null), "displayValue").unwrap_or("").to_ascii_lowercase();
        let shootout = event.get("shootout").and_then(Value::as_bool) == Some(true) || period.unwrap_or(0) >= 5
            || period_text.contains("shootout") || period_text.contains("penalt");
        let shootout_scored = if !shootout { Value::Null }
            else if ["miss","saved","wide","off target","not scored"].iter().any(|v| lower.contains(v)) { json!(false) }
            else if ["scored","converted","made","penalty goal"].iter().any(|v| lower.contains(v)) { json!(true) }
            else { event.get("scoringPlay").cloned().unwrap_or(Value::Null) };
        let clock = event.pointer("/clock/displayValue").cloned().unwrap_or(Value::Null);
        events.push(json!({
            "id":id,"kind":kind,"description":if second_yellow {format!("Second Yellow Card — {}",description)} else {description.to_string()},
            "elapsedSeconds":event.pointer("/clock/value").and_then(Value::as_f64).map(|v|v as i64),
            "displayClock":clock,"teamId":event.pointer("/team/id"),"playerNames":players_involved,
            "isPenalty":penalty,"isOwnGoal":own_goal,"periodNumber":period,
            "isShootoutAttempt":shootout,"shootoutScored":shootout_scored
        }));
    }

    let mut shootout_events = Vec::new();
    if let Some(teams) = payload.get("shootout").and_then(Value::as_array) {
        for (team_index, team) in teams.iter().enumerate() {
            let team_id = json_text(team, "id").or_else(|| json_text(team, "team")).unwrap_or("");
            if let Some(shots) = team.get("shots").and_then(Value::as_array) {
                for (shot_index, shot) in shots.iter().enumerate() {
                    let scored = shot.get("didScore").and_then(Value::as_bool);
                    let Some(scored) = scored else { continue };
                    let round = shot.get("shotNumber").and_then(Value::as_i64).unwrap_or((shot_index + 1) as i64);
                    let key = format!("{}#{}", team_id, round);
                    if !seen.insert(key) { continue; }
                    shootout_events.push(json!({
                        "id":json_text(shot,"id").map(|v|format!("shootout-{}",v)).unwrap_or_else(||format!("shootout-{}-{}",team_index,round)),
                        "kind":"penalty","description":if scored {"Penalty - Scored"} else {"Penalty - Missed"},
                        "teamId":team_id,"playerNames":json_text(shot,"player").map(|v|vec![v]).unwrap_or_default(),
                        "isPenalty":true,"isOwnGoal":false,"periodNumber":5,"isShootoutAttempt":true,
                        "shootoutScored":scored,"shootoutRound":round
                    }));
                }
            }
        }
    }
    events.extend(shootout_events);
    events.sort_by_key(|event| event.get("elapsedSeconds").and_then(Value::as_i64).unwrap_or(i64::MAX));

    let commentary: Vec<Value> = payload.get("commentary").and_then(|c| c.get("items").or(Some(c)))
        .and_then(Value::as_array).into_iter().flatten().filter_map(|item| {
            let text = json_text(item, "text")?;
            Some(json!({"id":json_text(item,"id"),"clock":json_text(item,"time").or_else(||json_text(item.pointer("/clock").unwrap_or(&Value::Null),"displayValue")),"text":text}))
        }).collect();
    let officials: Vec<String> = payload.pointer("/gameInfo/officials").and_then(Value::as_array).into_iter().flatten()
        .filter_map(|o|json_text(o,"fullName").or_else(||json_text(o,"displayName")).map(str::to_string)).collect();

    json!({
        "id":format!("espn:{}",event_id),"providerId":"espn","providerEventId":event_id,
        "summary":commentary.first().and_then(|v|v.get("text")),
        "venueName":payload.pointer("/gameInfo/venue/fullName").or_else(||competition.pointer("/venue/fullName")),
        "attendance":payload.pointer("/gameInfo/attendance").or_else(||competition.pointer("/attendance")).and_then(|v|json_int(v).or_else(||v.get("value").and_then(json_int))),
        "officials":officials,"teamStatistics":team_statistics,"formations":formations,"players":players,"events":events,
        "commentary":commentary,"receivedAt":chrono::Utc::now().to_rfc3339()
    })
}

fn normalize_scoreboard(slug: &str, payload: &Value) -> Vec<Value> {
    let league = payload.get("leagues").and_then(Value::as_array).and_then(|a| a.first()).unwrap_or(&Value::Null);
    let events = payload.get("events").and_then(Value::as_array).cloned().unwrap_or_default();
    events.iter().filter_map(|event| {
        let competition = event.get("competitions").and_then(Value::as_array).and_then(|a| a.first())?;
        let competitors = competition.get("competitors").and_then(Value::as_array)?;
        let home = competitors.iter().find(|c| json_text(c, "homeAway") == Some("home"))?;
        let away = competitors.iter().find(|c| json_text(c, "homeAway") == Some("away"))?;
        let home_team = home.get("team")?;
        let away_team = away.get("team")?;
        let status = competition.get("status").unwrap_or(&Value::Null);
        let (state, period) = normalize_match_state(status);
        let period_number = status.get("period").cloned().unwrap_or(Value::Null);
        let event_id = json_text(event, "id")?;
        let details = competition.get("details").and_then(Value::as_array).cloned().unwrap_or_default();
        let mut attempts: std::collections::HashMap<String, i64> = std::collections::HashMap::new();
        let mut mapped_events: Vec<Value> = details.iter().enumerate().map(|(i, item)| {
            let mut mapped = normalize_event(item, format!("{}-{}", event_id, i));
            if mapped["isShootoutAttempt"] == true {
                if let Some(team) = mapped.get("teamId").and_then(Value::as_str) {
                    let count = attempts.entry(team.to_string()).or_insert(0);
                    *count += 1;
                    mapped["shootoutRound"] = json!(*count);
                }
            }
            mapped
        }).collect();
        let stats = |competitor: &Value| -> Vec<Value> {
            competitor.get("statistics").and_then(Value::as_array).into_iter().flatten()
                .filter_map(|s| Some(json!({
                    "name": json_text(s, "name")?,
                    "abbreviation": json_text(s, "abbreviation"),
                    "displayValue": json_text(s, "displayValue")?
                }))).collect()
        };
        let team = |value: &Value| json!({
            "id": json_text(value, "id"),
            "name": json_text(value, "displayName").unwrap_or("Unknown"),
            "shortName": json_text(value, "shortDisplayName"),
            "abbreviation": json_text(value, "abbreviation"),
            "logoUrl": json_text(value, "logo")
        });
        let home_shootout = home.get("shootoutScore").and_then(json_int);
        let away_shootout = away.get("shootoutScore").and_then(json_int);
        Some(json!({
            "id": format!("espn:{}", event_id),
            "providerId": "espn",
            "providerEventId": event_id,
            "leagueSlug": slug,
            "competition": {
                "id": json_text(league, "id").unwrap_or("unknown"),
                "name": json_text(league, "name").unwrap_or("Unknown competition"),
                "abbreviation": json_text(league, "abbreviation"),
                "logoUrl": league.pointer("/logos/0/href"),
                "seasonYear": league.pointer("/season/year")
            },
            "kickoffAt": event.get("date").or_else(|| competition.get("date")).cloned().unwrap_or(Value::Null),
            "homeTeam": team(home_team),
            "awayTeam": team(away_team),
            "homeScore": home.get("score").and_then(json_int),
            "awayScore": away.get("score").and_then(json_int),
            "homeShootoutScore": home_shootout,
            "awayShootoutScore": away_shootout,
            "state": state,
            "periodNumber": period_number,
            "period": period,
            "elapsedSeconds": status.get("clock").and_then(Value::as_f64).map(|v| v as i64),
            "displayClock": status.get("displayClock"),
            "events": mapped_events,
            "homeStatistics": stats(home),
            "awayStatistics": stats(away),
            "venueName": competition.pointer("/venue/fullName"),
            "venueCity": competition.pointer("/venue/address/city"),
            "rawStatus": status.pointer("/type/name").or_else(|| status.pointer("/type/state")),
            "seasonLabel": league.pointer("/season/slug").and_then(Value::as_str).and_then(|s| s.get(0..7)).filter(|s| s.as_bytes().get(4) == Some(&b'-')),
        }))
    }).collect()
}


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

        let force = params.get("force").and_then(Value::as_bool).unwrap_or(false);
        let cache_dir = self.football_cache_dir().join("scoreboards");
        let mut latest: Vec<(String, Result<Value, String>)> = Vec::with_capacity(slugs.len());
        let mut pending = Vec::new();
        let mut fresh_cache_slugs = HashSet::new();

        // Cache only suppresses duplicate scoreboard requests for a short window.
        // Explicit refresh always bypasses it, while older cache remains the network fallback.
        const SCOREBOARD_CACHE_TTL: Duration = Duration::from_secs(30);
        for slug in &slugs {
            let cache_path = cache_dir.join(format!(
                "{}_{}.json",
                date.as_deref().unwrap_or("current"),
                slug
            ));
            if !force {
                let fresh = tokio::fs::metadata(&cache_path).await.ok()
                    .and_then(|metadata| metadata.modified().ok())
                    .and_then(|modified| modified.elapsed().ok())
                    .map(|age| age <= SCOREBOARD_CACHE_TTL)
                    .unwrap_or(false);
                if fresh {
                    if let Ok(bytes) = tokio::fs::read(&cache_path).await {
                        if let Ok(payload) = serde_json::from_slice::<Value>(&bytes) {
                            fresh_cache_slugs.insert(slug.clone());
                            latest.push((slug.clone(), Ok(payload)));
                            continue;
                        }
                    }
                }
            }
            pending.push(slug.clone());
        }

        let first = self.fetch_scoreboard_batch(&pending, date.as_deref()).await;
        let failed: Vec<String> = first.iter()
            .filter(|(_, result)| result.is_err())
            .map(|(slug, _)| slug.clone())
            .collect();
        latest.extend(first);
        if !failed.is_empty() {
            tokio::time::sleep(Duration::from_millis(600)).await;
            let retried = self.fetch_scoreboard_batch(&failed, date.as_deref()).await;
            for (slug, result) in retried {
                if let Some(entry) = latest.iter_mut().find(|(existing, _)| existing == &slug) {
                    *entry = (slug, result);
                }
            }
        }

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
                    let cache_hit = fresh_cache_slugs.contains(&slug);
                    if !cache_hit {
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
                    }
                    items.push(json!({ "leagueSlug": slug, "data": payload, "matches": normalize_scoreboard(&slug, &payload), "stale": false, "cacheHit": cache_hit, "error": null }));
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
                    let matches = cached.as_ref()
                        .map(|payload| normalize_scoreboard(&slug, payload))
                        .unwrap_or_default();
                    items.push(json!({
                        "leagueSlug": slug,
                        "data": cached,
                        "matches": matches,
                        "stale": stale,
                        "cacheHit": false,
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
        let payload = self.fetch_espn_json(&path, &query).await?;
        if snapshot_only {
            Ok(payload)
        } else {
            Ok(normalize_detail(event, &payload))
        }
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
    use super::{normalize_date, normalize_detail, normalize_match_state, normalize_scoreboard, valid_event_id, valid_league_slug};
    use serde_json::json;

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

    #[test]
    fn maps_extra_time_penalties_and_shootout_score_without_losing_regular_score() {
        let payload = json!({
            "leagues": [{
                "id": "123", "name": "International Cup", "abbreviation": "IC",
                "season": {"year": 2026, "slug": "2026-international-cup"},
                "logos": [{"href": "https://example.com/league.png"}]
            }],
            "events": [{
                "id": "401234567",
                "date": "2026-12-08T18:00:00Z",
                "competitions": [{
                    "status": {"period": 5, "clock": 0, "displayClock": "PK", "type": {
                        "name": "STATUS_IN_PROGRESS", "state": "in", "description": "Penalties"
                    }},
                    "competitors": [
                        {"homeAway": "home", "score": "2", "shootoutScore": "5", "team": {
                            "id": "h", "displayName": "Home", "shortDisplayName": "H", "abbreviation": "H", "logo": "https://example.com/h.png"
                        }},
                        {"homeAway": "away", "score": 2, "shootoutScore": 4, "team": {
                            "id": "a", "displayName": "Away", "shortDisplayName": "A", "abbreviation": "A"
                        }}
                    ],
                    "details": [
                        {"type":{"text":"Penalty Scored"}, "shootout":true, "scoringPlay":true, "team":{"id":"h"}, "period":{"number":5}},
                        {"type":{"text":"Penalty Saved"}, "shootout":true, "scoringPlay":false, "team":{"id":"a"}, "period":{"number":5}}
                    ],
                    "venue":{"fullName":"National Stadium","address":{"city":"London"}}
                }]
            }]
        });
        let matches = normalize_scoreboard("fifa.world", &payload);
        assert_eq!(matches.len(), 1);
        let match_data = &matches[0];
        assert_eq!(match_data["state"], "penalties");
        assert_eq!(match_data["period"], "penalties");
        assert_eq!(match_data["homeScore"], 2);
        assert_eq!(match_data["awayScore"], 2);
        assert_eq!(match_data["homeShootoutScore"], 5);
        assert_eq!(match_data["awayShootoutScore"], 4);
        assert_eq!(match_data["events"][0]["shootoutScored"], true);
        assert_eq!(match_data["events"][1]["shootoutScored"], false);
        assert_eq!(match_data["events"][0]["shootoutRound"], 1);
        assert_eq!(match_data["venueCity"], "London");
    }

    #[test]
    fn normalizes_espn_detail_events_lineups_statistics_and_shootout() {
        let payload = json!({
            "header":{"id":"401234567","competitions":[{"competitors":[
                {"homeAway":"home","team":{"id":"h"}},
                {"homeAway":"away","team":{"id":"a"}}
            ]}]},
            "boxscore":{
                "teams":[{"team":{"id":"h"},"statistics":[{"displayName":"Total Shots","displayValue":"12"}]}],
                "players":[{"team":{"id":"h"},"statistics":[{"name":"General","labels":["Goals"],"athletes":[
                    {"athlete":{"id":"p1","displayName":"Player One"},"stats":["1"]}
                ]}]}]
            },
            "rosters":[{"team":{"id":"h"},"formation":"4-3-3","roster":[
                {"athlete":{"id":"p1","displayName":"Player One"},"starter":true,"jersey":"9","position":{"displayName":"Forward"}}
            ]}],
            "keyEvents":[
                {"id":"g1","text":"Goal","scoringPlay":true,"team":{"id":"h"},"clock":{"value":1200,"displayValue":"20'"}},
                {"id":"p1","text":"Penalty Missed","penaltyKick":true,"team":{"id":"a"},"clock":{"value":2400,"displayValue":"40'"}}
            ],
            "plays":[{"id":"g1","text":"Goal","scoringPlay":true}],
            "shootout":[{"id":"h","shots":[{"id":"s1","player":"Player One","shotNumber":1,"didScore":true}]}],
            "commentary":{"items":[{"id":"c1","time":"20'","text":"Goal commentary"}]},
            "gameInfo":{"venue":{"fullName":"Test Stadium"},"officials":[{"fullName":"Referee"}]}
        });
        let detail = normalize_detail("401234567", &payload);
        assert_eq!(detail["events"].as_array().unwrap().len(), 3);
        assert_eq!(detail["events"][0]["kind"], "goal");
        assert_eq!(detail["events"][1]["kind"], "penalty");
        assert_eq!(detail["events"][2]["shootoutScored"], true);
        assert_eq!(detail["players"][0]["isStarter"], true);
        assert_eq!(detail["players"][0]["jersey"], "9");
        assert_eq!(detail["teamStatistics"][0]["statistics"][0]["displayValue"], "12");
        assert_eq!(detail["venueName"], "Test Stadium");
    }

    #[test]
    fn maps_completed_and_extra_time_statuses() {
        let finished = json!({"period": 2, "type": {"state": "post", "completed": true}});
        let extra = json!({"period": 3, "type": {"state": "in", "description": "Extra Time"}});
        assert_eq!(normalize_match_state(&finished).0, "finished");
        assert_eq!(normalize_match_state(&extra), ("extraTime", "extraTimeFirstHalf"));
    }
}
