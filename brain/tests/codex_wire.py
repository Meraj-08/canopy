"""Strict offline checker for decoded synthetic Responses requests only."""

_FIELDS = {
    "type", "model", "stream", "previous_response_id", "input", "tools", "tool_choice",
    "parallel_tool_calls", "reasoning", "store", "include", "prompt_cache_key", "generate",
    "text", "client_metadata",
}
_METADATA = {
    "session_id", "turn_id", "root_turn_id", "thread_id", "x-codex-window-id",
    "x-codex-ws-stream-request-start-ms", "x-codex-turn-metadata", "mcp_attribution",
    "x-codex-installation-id", "guardian_credits_requested", "ws_request_header_x_openai_internal_codex_responses_lite",
}
_KINDS = {
    "model.base_instructions", "generic.developer_instructions", "host_skills.instructions",
    "permissions.instructions", "collaboration_mode.instructions", "environments.environment_context", "user.text", "user.image",
}


def _message(item):
    if (not isinstance(item, dict) or item.get("type") != "message"
            or item.keys() != {"type", "id", "role", "content", "internal_chat_message_metadata_passthrough"}
            or item["role"] not in ("developer", "user") or not isinstance(item["id"], str)):
        return False
    meta = item["internal_chat_message_metadata_passthrough"]
    content = item["content"]
    if (not isinstance(meta, dict) or meta.keys() - {"turn_id", "create_time", "content_item_kinds", "content_item_metadata"}
            or not isinstance(content, list) or not content
            or not isinstance(meta.get("content_item_kinds"), list)
            or len(meta["content_item_kinds"]) != len(content)
            or not all(isinstance(k, str) and k in _KINDS for k in meta["content_item_kinds"])
            or any(isinstance(meta.get(key), (dict, list)) for key in ("turn_id", "create_time"))):
        return False
    if "content_item_metadata" in meta:
        details = meta["content_item_metadata"]
        if not isinstance(details, list) or len(details) != len(content):
            return False
        if any(detail not in (
            {"provenance": {"type": "user"}},
            {"provenance": {"type": "harness", "hook": False}},
            {"provenance": {"type": "developer_instructions", "from_additional_requirements": False}},
        ) for detail in details):
            return False
    for part in content:
        if not isinstance(part, dict):
            return False
        if part.get("type") == "input_text":
            if part.keys() != {"type", "text"} or not isinstance(part["text"], str):
                return False
        elif part.get("type") == "input_image":
            if (part.keys() - {"type", "image_url", "detail"} or part.get("detail", "high") != "high"
                    or not isinstance(part.get("image_url"), str)):
                return False
        else:
            return False
    return True


def verified_inventory(body):
    if (not isinstance(body, dict) or body.keys() - _FIELDS
            or body.get("type", "response.create") != "response.create"
            or body.get("tool_choice") != "auto" or body.get("tools", []) != []
            or not isinstance(body.get("input"), list) or (not body["input"] and body.get("generate") is not False)
            or not all(_message(item) for item in body["input"])):
        return False
    for key in _FIELDS - {"input", "tools", "reasoning", "text", "include", "client_metadata"}:
        if isinstance(body.get(key), (dict, list)):
            return False
    for key, fields in (("reasoning", {"summary", "effort", "context"}), ("text", {"verbosity"}),
                        ("client_metadata", _METADATA)):
        data = body.get(key, {})
        if not isinstance(data, dict) or data.keys() - fields or not all(isinstance(v, str) for v in data.values()):
            return False
    if body.get("reasoning", {}).get("context", "all_turns") != "all_turns":
        return False
    return (body.get("include") == ["reasoning.encrypted_content"]
            and body.get("client_metadata", {}).get("mcp_attribution") == '{"status":"none"}')
