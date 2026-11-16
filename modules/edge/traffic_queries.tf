# Saved Athena queries for the traffic workgroup (Athena console -> Query
# editor -> workgroup <name>-traffic -> Saved queries). Each covers the last
# 30 days; change the interval in the query to look further back.
#
# Visitors are approximate: CloudFront knows no user ID, so a visitor is one IP
# address + browser (user agent). Page views are HTML documents (the landing
# page, /app, /display/... share links, /privacy...), not assets or API calls.

locals {
  traffic_days = 30

  # Shared by every page-level query. CloudFront writes the user agent URL
  # encoded, so it is decoded before matching.
  traffic_pages_cte = <<-SQL
    WITH pages AS (
      SELECT
        dt,
        cs_uri_stem,
        cs_referer,
        c_country,
        lower(url_decode(cs_user_agent)) AS ua,
        c_ip || '|' || cs_user_agent AS visitor
      FROM cloudfront_logs
      WHERE dt >= date_format(current_date - INTERVAL '${local.traffic_days}' DAY, '%Y/%m/%d')
        AND cs_method = 'GET'
        AND sc_status IN ('200', '304')
        AND cs_uri_stem NOT LIKE '/api/%'
        AND (cs_uri_stem NOT LIKE '%.%' OR cs_uri_stem LIKE '%.html')
        AND NOT regexp_like(lower(url_decode(cs_user_agent)),
          'bot|crawl|spider|slurp|monitor|uptime|curl|wget|python|go-http|headless|preview|facebookexternalhit')
    )
  SQL

  traffic_queries = {
    "daily-traffic" = {
      description = "Per day: page views, visitors, landing-page and app visitors, shared-diagram views."
      sql         = <<-SQL
        ${local.traffic_pages_cte}
        SELECT
          replace(dt, '/', '-') AS day,
          count(*) AS page_views,
          count(DISTINCT visitor) AS visitors,
          count(DISTINCT CASE WHEN cs_uri_stem IN ('/', '/index.html') THEN visitor END) AS landing_visitors,
          count(DISTINCT CASE WHEN cs_uri_stem LIKE '/app%' THEN visitor END) AS app_visitors,
          count_if(cs_uri_stem LIKE '/display/%') AS shared_diagram_views
        FROM pages
        GROUP BY 1
        ORDER BY 1 DESC
      SQL
    }

    "landing-to-app" = {
      description = "Per day: visitors who saw the landing page, and how many of them opened the app that day."
      sql         = <<-SQL
        ${local.traffic_pages_cte}
        , per_visitor AS (
          SELECT
            dt,
            visitor,
            bool_or(cs_uri_stem IN ('/', '/index.html')) AS landed,
            bool_or(cs_uri_stem LIKE '/app%') AS opened_app
          FROM pages
          GROUP BY 1, 2
        )
        SELECT
          replace(dt, '/', '-') AS day,
          count_if(landed) AS landing_visitors,
          count_if(landed AND opened_app) AS then_opened_app,
          round(100.0 * count_if(landed AND opened_app) / nullif(count_if(landed), 0), 1) AS conversion_pct
        FROM per_visitor
        GROUP BY 1
        ORDER BY 1 DESC
      SQL
    }

    "top-referrers" = {
      description = "Where visitors come from: other sites that linked to this one."
      sql         = <<-SQL
        ${local.traffic_pages_cte}
        SELECT
          url_extract_host(url_decode(cs_referer)) AS source,
          count(DISTINCT visitor) AS visitors,
          count(*) AS page_views
        FROM pages
        WHERE cs_referer <> '-'
          -- not this site, and not the sign-in round trip (Cognito, Google)
          AND url_extract_host(url_decode(cs_referer)) <> '${var.domain_name}'
          AND url_extract_host(url_decode(cs_referer)) NOT LIKE '%.amazoncognito.com'
          AND url_extract_host(url_decode(cs_referer)) <> 'accounts.google.com'
        GROUP BY 1
        ORDER BY 2 DESC
        LIMIT 25
      SQL
    }

    "countries" = {
      description = "Visitors and page views by country."
      sql         = <<-SQL
        ${local.traffic_pages_cte}
        SELECT
          coalesce(nullif(c_country, '-'), 'unknown') AS country,
          count(DISTINCT visitor) AS visitors,
          count(*) AS page_views
        FROM pages
        GROUP BY 1
        ORDER BY 2 DESC
      SQL
    }

    "top-pages" = {
      description = "Most viewed pages; share links are grouped as /display/*, /index.html counts as /."
      sql         = <<-SQL
        ${local.traffic_pages_cte}
        SELECT
          CASE
            WHEN cs_uri_stem LIKE '/display/%' THEN '/display/*'
            WHEN cs_uri_stem = '/index.html' THEN '/'
            ELSE cs_uri_stem
          END AS page,
          count(DISTINCT visitor) AS visitors,
          count(*) AS page_views
        FROM pages
        GROUP BY 1
        ORDER BY 3 DESC
        LIMIT 25
      SQL
    }

    "devices-and-browsers" = {
      description = "Visitors by device type and browser."
      sql         = <<-SQL
        ${local.traffic_pages_cte}
        SELECT
          CASE
            WHEN regexp_like(ua, 'ipad|tablet') THEN 'tablet'
            WHEN regexp_like(ua, 'mobi|android|iphone') THEN 'mobile'
            ELSE 'desktop'
          END AS device,
          CASE
            WHEN ua LIKE '%edg/%' THEN 'Edge'
            WHEN ua LIKE '%opr/%' THEN 'Opera'
            WHEN ua LIKE '%firefox/%' THEN 'Firefox'
            WHEN ua LIKE '%chrome/%' OR ua LIKE '%crios/%' THEN 'Chrome'
            WHEN ua LIKE '%safari/%' THEN 'Safari'
            ELSE 'Other'
          END AS browser,
          count(DISTINCT visitor) AS visitors
        FROM pages
        GROUP BY 1, 2
        ORDER BY 3 DESC
      SQL
    }

    "api-health" = {
      description = "Per day for /api/*: requests, 4xx and 5xx responses, and p95 response time."
      sql         = <<-SQL
        SELECT
          replace(dt, '/', '-') AS day,
          count(*) AS requests,
          count_if(sc_status LIKE '4%') AS client_errors,
          count_if(sc_status LIKE '5%') AS server_errors,
          round(approx_percentile(try_cast(time_taken AS double), 0.95), 3) AS p95_seconds
        FROM cloudfront_logs
        WHERE dt >= date_format(current_date - INTERVAL '${local.traffic_days}' DAY, '%Y/%m/%d')
          AND cs_uri_stem LIKE '/api/%'
        GROUP BY 1
        ORDER BY 1 DESC
      SQL
    }
  }
}

resource "aws_athena_named_query" "traffic" {
  for_each = local.traffic_queries

  name        = each.key
  description = each.value.description
  workgroup   = aws_athena_workgroup.traffic.id
  database    = aws_glue_catalog_database.traffic.name
  query       = each.value.sql
}

# Product-event queries never use account IDs. Session IDs are ephemeral.
resource "aws_athena_named_query" "product" {
  for_each = {
    "product-feature-usage" = {
      description = "Observed events and browser sessions by feature and day."
      sql         = <<-SQL
        SELECT dt, event_name, count(DISTINCT event_id) AS events,
               count(DISTINCT session_id) AS browser_sessions
        FROM product_events
        WHERE dt >= date_format(current_date - INTERVAL '30' DAY, '%Y-%m-%d')
        GROUP BY dt, event_name ORDER BY dt DESC, events DESC
      SQL
    }
    "product-agent-adoption" = {
      description = "Successful AI messages and approved agent proposals per day."
      sql         = <<-SQL
        SELECT dt,
          count(DISTINCT IF(event_name = 'ai_message_sent', event_id, NULL)) AS ai_messages,
          count(DISTINCT IF(event_name = 'agent_proposal_approved', event_id, NULL)) AS approved_proposals
        FROM product_events
        WHERE dt >= date_format(current_date - INTERVAL '30' DAY, '%Y-%m-%d')
        GROUP BY dt ORDER BY dt DESC
      SQL
    }
  }
  name        = each.key
  description = each.value.description
  workgroup   = aws_athena_workgroup.traffic.id
  database    = aws_glue_catalog_database.traffic.name
  query       = each.value.sql
}
