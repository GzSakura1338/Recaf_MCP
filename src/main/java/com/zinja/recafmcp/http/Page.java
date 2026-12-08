package com.zinja.recafmcp.http;

import com.google.gson.JsonArray;
import com.google.gson.JsonObject;

import java.util.function.Supplier;

/**
 * Collects one page of search hits while counting all of them, so a search with
 * hundreds of thousands of hits builds JSON for the requested page only. The
 * envelope matches {@link JsonResponses#paginated}.
 */
public final class Page {
    private final int offset;
    private final int limit;
    private final JsonArray items = new JsonArray();
    private int total;

    public Page(int offset, int limit) {
        this.offset = Math.max(0, offset);
        this.limit = limit;
    }

    public static Page of(Request req) {
        return new Page(req.queryInt("offset", 0), req.queryInt("limit", 0));
    }

    public void add(Supplier<JsonObject> hit) {
        if (total >= offset && (limit <= 0 || total < offset + limit)) items.add(hit.get());
        total++;
    }

    public JsonObject envelope(String itemsKey) {
        int from = Math.min(offset, total);
        int to = limit <= 0 ? total : Math.min(from + limit, total);

        JsonObject pagination = new JsonObject();
        pagination.addProperty("total", total);
        pagination.addProperty("offset", from);
        pagination.addProperty("limit", limit);
        pagination.addProperty("count", items.size());
        pagination.addProperty("has_more", to < total);

        JsonObject envelope = new JsonObject();
        envelope.addProperty("type", "paginated-list");
        envelope.add(itemsKey, items);
        envelope.add("items", items);
        envelope.add("pagination", pagination);
        return envelope;
    }
}
