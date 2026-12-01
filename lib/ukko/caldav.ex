defmodule Ukko.CalDAV do
  @moduledoc """
  Thundermail CalDAV client using `Req`.
  """

  alias Ukko.{FastCache, ICal}

  @caldav_soft_ttl_seconds 20
  @caldav_max_stale_seconds 60

  @doc """
  Fetches calendar events between `start_iso` and `end_iso` (optional), backed by
  `Ukko.FastCache` Stale-While-Revalidate ETS caching for sub-millisecond reads and
  instant range navigation. Pass `force_refresh: true` to bypass cache on manual refresh.
  """
  def list_events(start_iso \\ nil, end_iso \\ nil, opts \\ []) do
    force_refresh = Keyword.get(opts, :force_refresh, false)

    case FastCache.fetch_swr(
           FastCache.caldav_key(),
           @caldav_soft_ttl_seconds,
           force_refresh,
           &fetch_all_parsed_calendars/0,
           max_stale_seconds: @caldav_max_stale_seconds
         ) do
      {:ok, parsed_calendars} ->
        events =
          Enum.flat_map(parsed_calendars, fn parsed_cal ->
            ICal.expand_parsed_calendar(parsed_cal, start_iso, end_iso)
          end)

        {:ok, events}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  end

  @doc """
  Warms the primary CalDAV ETS cache on startup or in the background.
  """
  def warm_cache do
    list_events(nil, nil, force_refresh: true)
  end

  defp fetch_all_parsed_calendars do
    with {:ok, cfg} <- get_config() do
      xml_body = build_report_xml(nil, nil)

      itip_task = Task.async(fn -> fetch_itip_inbox_ics_blobs(cfg) end)
      jmap_task = Task.async(fn -> fetch_jmap_reply_ics_blobs(cfg) end)

      report_res =
        Req.request(
          method: "REPORT",
          url: cfg.url,
          auth: {:basic, "#{cfg.user}:#{cfg.pass}"},
          headers: [
            {"depth", "1"},
            {"content-type", "application/xml; charset=utf-8"}
          ],
          body: xml_body,
          decode_body: false,
          receive_timeout: 30_000,
          connect_options: [timeout: 15_000],
          retry: :transient,
          max_retries: 2
        )

      itip_blobs =
        case Task.yield(itip_task, 6_000) || Task.shutdown(itip_task) do
          {:ok, list} when is_list(list) -> list
          _ -> []
        end

      jmap_blobs =
        case Task.yield(jmap_task, 6_000) || Task.shutdown(jmap_task) do
          {:ok, list} when is_list(list) -> list
          _ -> []
        end

      case report_res do
        {:ok, %Req.Response{status: status, body: body}} when status in [200, 207] ->
          xml_str = to_string(body)
          reply_index = ICal.parse_itip_replies(itip_blobs ++ jmap_blobs)
          FastCache.put_itip_replies(reply_index)

          raw_resources_map = build_uid_resources_index(xml_str, cfg.url)
          combined_ics = build_combined_ics(xml_str)
          raw_parsed_cal = ICal.parse_calendar_data(combined_ics)

          {{_vtz, raw_vevents, _overrides} = merged_cal, repaired_by_uid} =
            ICal.merge_itip_replies_into_parsed(raw_parsed_cal, reply_index)

          resources_map = apply_repairs_to_resources_map(raw_resources_map, repaired_by_uid, cfg)
          FastCache.put_caldav_resources(resources_map)

          parsed_calendars = if raw_vevents == [], do: [], else: [merged_cal]

          {:ok, parsed_calendars}

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, {:caldav_error, status, body}}

        {:error, exception} ->
          {:error, exception}
      end
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  end

  defp apply_repairs_to_resources_map(resources_map, repaired_by_uid, _cfg)
       when map_size(repaired_by_uid) == 0 do
    resources_map
  end

  defp apply_repairs_to_resources_map(resources_map, repaired_by_uid, cfg) do
    {updated_map, persist_jobs} =
      Enum.reduce(repaired_by_uid, {resources_map, []}, fn {uid, status_by_email}, {acc_map, jobs} ->
        case Map.get(acc_map, uid) do
          [primary | rest] ->
            patched_ics = ICal.patch_ics_partstat(primary.ics, status_by_email)

            if patched_ics != primary.ics do
              next_primary = %{primary | ics: patched_ics}
              {Map.put(acc_map, uid, [next_primary | rest]), [{primary.url, patched_ics} | jobs]}
            else
              {acc_map, jobs}
            end

          _ ->
            {acc_map, jobs}
        end
      end)

    if persist_jobs != [] do
      # Silently heal stale PARTSTAT=NEEDS-ACTION on CalDAV (Schedule-Reply: F avoids re-emailing invitees)
      Task.start(fn ->
        Enum.each(persist_jobs, fn {url, patched_ics} ->
          _ =
            Req.put(url,
              auth: {:basic, "#{cfg.user}:#{cfg.pass}"},
              headers: [
                {"content-type", "text/calendar; charset=utf-8"},
                {"schedule-reply", "F"}
              ],
              body: patched_ics,
              decode_body: false,
              receive_timeout: 15_000
            )
        end)
      end)
    end

    updated_map
  end

  defp fetch_itip_inbox_ics_blobs(cfg) do
    case derive_itip_inbox_url(cfg.url, cfg.user) do
      nil ->
        []

      inbox_url ->
        propfind_xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <D:propfind xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
          <D:prop>
            <D:getetag/>
            <C:calendar-data/>
          </D:prop>
        </D:propfind>
        """

        case Req.request(
               method: "PROPFIND",
               url: inbox_url,
               auth: {:basic, "#{cfg.user}:#{cfg.pass}"},
               headers: [
                 {"depth", "1"},
                 {"content-type", "application/xml; charset=utf-8"}
               ],
               body: propfind_xml,
               decode_body: false,
               receive_timeout: 5_500,
               connect_options: [timeout: 4_000]
             ) do
          {:ok, %Req.Response{status: status, body: body}} when status in [200, 207] ->
            body
            |> to_string()
            |> FastCache.extract_xml_tag_bodies("calendar-data")
            |> Enum.filter(&(String.trim(&1) != ""))

          _ ->
            []
        end
    end
  rescue
    _ -> []
  end

  defp derive_itip_inbox_url(caldav_url, user) when is_binary(caldav_url) do
    uri = URI.parse(caldav_url)

    cond do
      is_nil(uri.scheme) or is_nil(uri.host) ->
        nil

      match = Regex.run(~r{^/dav/cal/([^/]+)/}, uri.path || "", capture: :all_but_first) ->
        [principal_seg] = match
        %URI{uri | path: "/dav/itip/#{principal_seg}/inbox/", query: nil, fragment: nil}
        |> URI.to_string()

      is_binary(user) and String.trim(user) != "" ->
        encoded = URI.encode(String.trim(user), &URI.char_unreserved?/1)
        %URI{uri | path: "/dav/itip/#{encoded}/inbox/", query: nil, fragment: nil}
        |> URI.to_string()

      true ->
        nil
    end
  end

  defp fetch_jmap_reply_ics_blobs(cfg) do
    uri = URI.parse(cfg.url)

    if is_nil(uri.scheme) or is_nil(uri.host) do
      []
    else
      base_origin =
        %URI{scheme: uri.scheme, host: uri.host, port: uri.port}
        |> URI.to_string()

      jmap_url = base_origin <> "/jmap/"
      well_known_url = base_origin <> "/.well-known/jmap"

      with {:ok, %Req.Response{status: 200, body: session}} when is_map(session) <-
             Req.get(well_known_url,
               auth: {:basic, "#{cfg.user}:#{cfg.pass}"},
               receive_timeout: 4_000,
               connect_options: [timeout: 3_000]
             ),
           account_id when is_binary(account_id) and account_id != "" <-
             get_in(session, ["primaryAccounts", "urn:ietf:params:jmap:mail"]) do
        api_url =
          case session["apiUrl"] do
            u when is_binary(u) and u != "" ->
              if String.starts_with?(u, "http"), do: u, else: base_origin <> u

            _ ->
              jmap_url
          end

        query_payload = %{
          "using" => ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail"],
          "methodCalls" => [
            [
              "Email/query",
              %{
                "accountId" => account_id,
                "filter" => %{
                  "operator" => "OR",
                  "conditions" => [
                    %{"subject" => "Accepted:"},
                    %{"subject" => "Declined:"},
                    %{"subject" => "Tentative:"},
                    %{"text" => "METHOD:REPLY"}
                  ]
                },
                "sort" => [%{"property" => "receivedAt", "isAscending" => false}],
                "limit" => 25
              },
              "q1"
            ],
            [
              "Email/get",
              %{
                "accountId" => account_id,
                "#ids" => %{"resultOf" => "q1", "name" => "Email/query", "path" => "/ids"},
                "properties" => ["id", "bodyValues", "attachments"],
                "fetchAllBodyValues" => true
              },
              "g1"
            ]
          ]
        }

        case Req.post(api_url,
               auth: {:basic, "#{cfg.user}:#{cfg.pass}"},
               json: query_payload,
               receive_timeout: 5_000,
               connect_options: [timeout: 3_000]
             ) do
          {:ok, %Req.Response{status: 200, body: %{"methodResponses" => responses}}} ->
            extract_jmap_calendar_blobs(responses, base_origin, account_id, cfg)

          _ ->
            []
        end
      else
        _ -> []
      end
    end
  rescue
    _ -> []
  end

  defp extract_jmap_calendar_blobs(responses, base_origin, account_id, cfg) when is_list(responses) do
    Enum.flat_map(responses, fn
      ["Email/get", %{"list" => emails}, _tag] when is_list(emails) ->
        Enum.flat_map(emails, fn email ->
          body_values = Map.get(email, "bodyValues") || %{}

          inline_vals =
            body_values
            |> Map.values()
            |> Enum.flat_map(fn
              %{"value" => val} when is_binary(val) ->
                if String.contains?(val, "BEGIN:VCALENDAR"), do: [val], else: []

              _ ->
                []
            end)

          if inline_vals != [] do
            inline_vals
          else
            (Map.get(email, "attachments") || [])
            |> Enum.filter(fn att ->
              t = String.downcase(to_string(att["type"] || ""))
              n = String.downcase(to_string(att["name"] || ""))
              String.contains?(t, "calendar") or String.contains?(t, "ics") or String.ends_with?(n, ".ics")
            end)
            |> Enum.take(2)
            |> Enum.flat_map(fn att ->
              case att["blobId"] do
                blob_id when is_binary(blob_id) and blob_id != "" ->
                  dl_url = "#{base_origin}/jmap/download/#{account_id}/#{URI.encode(blob_id)}/reply.ics?accept=text/calendar"

                  case Req.get(dl_url,
                         auth: {:basic, "#{cfg.user}:#{cfg.pass}"},
                         decode_body: false,
                         receive_timeout: 3_500
                       ) do
                    {:ok, %Req.Response{status: 200, body: b}} ->
                      s = to_string(b)
                      if String.contains?(s, "BEGIN:VCALENDAR"), do: [s], else: []

                    _ ->
                      []
                  end

                _ ->
                  []
              end
            end)
          end
        end)

      _ ->
        []
    end)
  end

  defp extract_jmap_calendar_blobs(_, _, _, _), do: []

  @doc """
  Creates or updates a calendar event on the CalDAV server via `PUT <caldav_url><uid>.ics`.
  """
  def put_event(%{uid: uid} = event_attrs, opts \\ []) do
    ics_payload = ICal.build_ics(event_attrs)
    put_raw_ics(uid, ics_payload, opts)
  end

  @doc """
  Uploads a raw `.ics` payload to `<caldav_url><uid>.ics`.
  """
  def put_raw_ics(uid, ics_payload, opts \\ []) when is_binary(uid) and is_binary(ics_payload) do
    with {:ok, cfg} <- get_config() do
      event_url = build_event_url(cfg.url, uid)

      case put_raw_ics_to_url(event_url, ics_payload, uid, opts) do
        :ok -> {:ok, uid}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  Uploads a raw `.ics` payload directly to a resolved CalDAV resource URL and updates the
  in-memory ETS cache write-through so subsequent reads require zero cold `REPORT` round-trips.
  """
  def put_raw_ics_to_url(resource_url, ics_payload, uid \\ nil, opts \\ [])
      when is_binary(resource_url) and is_binary(ics_payload) do
    with {:ok, cfg} <- get_config() do
      is_internal_config =
        uid == "ukko-subscriptions-config" or
          String.contains?(resource_url, "ukko-subscriptions-config")

      schedule_reply = Keyword.get(opts, :schedule_reply, true)

      put_headers =
        if is_internal_config do
          [{"content-type", "text/calendar; charset=utf-8"}]
        else
          [
            {"content-type", "text/calendar; charset=utf-8"},
            {"schedule-reply", if(schedule_reply, do: "T", else: "F")}
          ]
        end

      case Req.put(resource_url,
             auth: {:basic, "#{cfg.user}:#{cfg.pass}"},
             headers: put_headers,
             body: ics_payload,
             decode_body: false,
             receive_timeout: 30_000,
             connect_options: [timeout: 15_000],
             retry: :transient,
             max_retries: 2
           ) do
        {:ok, %Req.Response{status: status}} when status in [200, 201, 204] ->
          unless is_internal_config do
            effective_uid = uid || extract_first_uid(ics_payload)
            write_through_upsert(effective_uid, resource_url, ics_payload)
          end

          :ok

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, {:caldav_error, status, body}}

        {:error, exception} ->
          {:error, exception}
      end
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  end

  @doc """
  Deletes any duplicate CalDAV resource URLs asynchronously in the background so
  housekeeping never blocks event save latency.
  """
  def delete_resource_urls(urls) when is_list(urls) do
    if urls != [] do
      Task.start(fn ->
        with {:ok, cfg} <- get_config() do
          Enum.each(urls, fn url ->
            _ =
              Req.delete(url,
                auth: {:basic, "#{cfg.user}:#{cfg.pass}"},
                headers: [{"schedule-reply", "F"}],
                decode_body: false,
                receive_timeout: 15_000
              )
          end)
        end
      end)
    end

    :ok
  rescue
    _ -> :ok
  end

  @doc """
  Fetches a raw `.ics` resource by `uid`, returning `{:ok, raw_ics}`.
  """
  def get_raw_ics(uid) when is_binary(uid) do
    case get_event_resource(uid) do
      {:ok, %{ics: ics}} -> {:ok, ics}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Resolves a CalDAV event by `uid` in <0.1 ms from the warm ETS UID-to-resource index when
  available, or fetches live from CalDAV when `force_fresh: true` is passed (used before event
  updates so recent client email RSVPs are never overwritten by a cached `.ics`).
  """
  def get_event_resource(uid, opts \\ []) when is_binary(uid) do
    force_fresh = Keyword.get(opts, :force_fresh, false)

    res =
      if not force_fresh and uid != "ukko-subscriptions-config" do
        case FastCache.get_caldav_uid_resources(uid) do
          {:hit, [primary | rest]} ->
            {:ok, %{url: primary.url, ics: primary.ics, duplicate_urls: Enum.map(rest, & &1.url)}}

          _ ->
            get_event_resource_uncached(uid)
        end
      else
        get_event_resource_uncached(uid)
      end

    case res do
      {:ok, %{ics: raw_ics} = found} when uid != "ukko-subscriptions-config" ->
        reply_index = FastCache.get_itip_replies()

        if map_size(reply_index) > 0 do
          parsed_single = ICal.parse_calendar_data(raw_ics)
          {_merged, repaired_by_uid} = ICal.merge_itip_replies_into_parsed(parsed_single, reply_index)

          case Map.get(repaired_by_uid, uid) do
            repairs when is_map(repairs) and map_size(repairs) > 0 ->
              {:ok, %{found | ics: ICal.patch_ics_partstat(raw_ics, repairs)}}

            _ ->
              {:ok, found}
          end
        else
          {:ok, found}
        end

      other ->
        other
    end
  end

  defp get_event_resource_uncached(uid) do
    with {:ok, cfg} <- get_config() do
      event_url = build_event_url(cfg.url, uid)

      case Req.get(event_url,
             auth: {:basic, "#{cfg.user}:#{cfg.pass}"},
             decode_body: false,
             receive_timeout: 20_000,
             connect_options: [timeout: 10_000],
             retry: :transient,
             max_retries: 1
           ) do
        {:ok, %Req.Response{status: 200, body: body}} ->
          {:ok, %{url: event_url, ics: to_string(body), duplicate_urls: []}}

        {:ok, %Req.Response{status: 404}} ->
          case lookup_all_event_resources_by_uid(cfg, uid) do
            [primary | rest] ->
              {:ok, %{url: primary.url, ics: primary.ics, duplicate_urls: Enum.map(rest, & &1.url)}}

            [] ->
              {:error, :not_found}
          end

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, {:caldav_error, status, body}}

        {:error, exception} ->
          {:error, exception}
      end
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  end

  @doc """
  Imports a raw `.ics` string containing one or more VEVENTs into the CalDAV calendar.
  """
  def import_ics(ics_text) when is_binary(ics_text) do
    chunks = ICal.split_ics_by_uid(ics_text)

    if chunks == [] do
      {:error, :no_events_found}
    else
      results =
        chunks
        |> Task.async_stream(
          fn {uid, single_ics} ->
            case put_raw_ics(uid, single_ics) do
              {:ok, ^uid} ->
                {:ok, uid}

              {:error, _} ->
                # Fallback: rebuild normalized .ics if server rejected vendor properties
                case ICal.parse_vevents(single_ics) do
                  [ev | _] ->
                    put_event(%{
                      uid: uid,
                      title: ev.title,
                      start: ev.start,
                      end: ev.end,
                      description: ev.description,
                      location: ev.location
                    })

                  [] ->
                    {:error, :invalid_event}
                end
            end
          end,
          max_concurrency: 6,
          timeout: 35_000,
          on_timeout: :kill_task
        )
        |> Enum.map(fn
          {:ok, res} -> res
          {:exit, reason} -> {:error, {:import_timeout, reason}}
        end)

      FastCache.invalidate_caldav()

      case Enum.find(results, &match?({:error, _}, &1)) do
        nil ->
          parsed_events = ICal.parse_vevents(ics_text)
          {:ok, parsed_events}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Deletes a calendar event on the CalDAV server via `DELETE <caldav_url><uid>.ics`.
  Explicitly includes RFC 6638 `Schedule-Reply: T` so Thundermail/Stalwart sends
  iTIP/iMIP cancellation notices to attendees (or a Declined reply if deleting an invite).
  """
  def delete_event(uid) when is_binary(uid) do
    with {:ok, cfg} <- get_config() do
      event_url = build_event_url(cfg.url, uid)
      sched_headers = [{"schedule-reply", "T"}]

      cached_urls =
        case FastCache.get_caldav_uid_resources(uid) do
          {:hit, [_ | _] = list} -> Enum.map(list, & &1.url)
          _ -> nil
        end

      results =
        if is_list(cached_urls) do
          # Fast path: we already know the exact resource URL(s) from ETS — zero REPORT needed!
          Enum.map(Enum.uniq(cached_urls), fn target_url ->
            Req.delete(target_url,
              auth: {:basic, "#{cfg.user}:#{cfg.pass}"},
              headers: sched_headers,
              decode_body: false,
              receive_timeout: 25_000,
              connect_options: [timeout: 15_000],
              retry: :transient,
              max_retries: 2
            )
          end)
        else
          # Cold cache fallback: try direct DELETE first, only run REPORT lookup on 404
          case Req.delete(event_url,
                 auth: {:basic, "#{cfg.user}:#{cfg.pass}"},
                 headers: sched_headers,
                 decode_body: false,
                 receive_timeout: 25_000,
                 connect_options: [timeout: 15_000],
                 retry: :transient,
                 max_retries: 2
               ) do
            {:ok, %Req.Response{status: 404}} ->
              discovered_urls =
                cfg
                |> lookup_all_event_resources_by_uid(uid)
                |> Enum.map(& &1.url)

              alt_urls =
                if String.contains?(uid, "@") do
                  [build_event_url(cfg.url, String.replace(uid, "@", "_"))]
                else
                  []
                end

              fallback_urls = Enum.uniq(discovered_urls ++ alt_urls) -- [event_url]

              Enum.map(fallback_urls, fn target_url ->
                Req.delete(target_url,
                  auth: {:basic, "#{cfg.user}:#{cfg.pass}"},
                  headers: sched_headers,
                  decode_body: false,
                  receive_timeout: 25_000,
                  connect_options: [timeout: 15_000],
                  retry: :transient,
                  max_retries: 1
                )
              end)

            direct_res ->
              [direct_res]
          end
        end

      write_through_delete(uid)

      hard_error =
        Enum.find_value(results, fn
          {:ok, %Req.Response{status: status}} when status in [200, 202, 204, 404] -> nil
          {:ok, %Req.Response{status: status, body: body}} -> {:caldav_error, status, body}
          {:error, exception} -> exception
        end)

      if is_nil(hard_error) do
        :ok
      else
        any_deleted? =
          Enum.any?(results, fn
            {:ok, %Req.Response{status: status}} when status in [200, 202, 204] -> true
            _ -> false
          end)

        if any_deleted?, do: :ok, else: {:error, hard_error}
      end
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  end

  @doc """
  Exports the user's entire primary Thundermail CalDAV calendar as a single RFC 5545
  `VCALENDAR` (`.ics`) string (excluding subscribed calendars and internal Ukko config).
  """
  def export_calendar_ics do
    with {:ok, cfg} <- get_config() do
      xml_body = build_report_xml(nil, nil)

      case Req.request(
             method: "REPORT",
             url: cfg.url,
             auth: {:basic, "#{cfg.user}:#{cfg.pass}"},
             headers: [
               {"depth", "1"},
               {"content-type", "application/xml; charset=utf-8"}
             ],
             body: xml_body,
             decode_body: false,
             receive_timeout: 30_000,
             connect_options: [timeout: 15_000],
             retry: :transient,
             max_retries: 2
           ) do
        {:ok, %Req.Response{status: status, body: body}} when status in [200, 207] ->
          {:ok, build_combined_ics(to_string(body))}

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, {:caldav_error, status, body}}

        {:error, exception} ->
          {:error, exception}
      end
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  end

  @doc """
  Combines all `<calendar-data>` blocks from a CalDAV `<multistatus>` XML response into a
  single RFC 5545 `VCALENDAR` document with normalized CRLF line endings, deduplicated
  `(UID, RECURRENCE-ID)` entries (keeping the highest revision), and refresh hints.
  """
  def build_combined_ics(xml_body) when is_binary(xml_body) do
    xml_body
    |> FastCache.extract_xml_tag_bodies("calendar-data")
    |> build_combined_ics_from_blobs()
  rescue
    _ ->
      "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//Thundercal//CalDAV Feed//EN\r\nEND:VCALENDAR\r\n"
  catch
    :exit, _ ->
      "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//Thundercal//CalDAV Feed//EN\r\nEND:VCALENDAR\r\n"
  end

  defp build_combined_ics_from_blobs(ics_blobs) when is_list(ics_blobs) do
    vtimezones =
      ics_blobs
      |> Enum.flat_map(fn ics ->
        normalized = normalize_crlf(ics)

        ~r/BEGIN:VTIMEZONE\r\n.*?END:VTIMEZONE/s
        |> Regex.scan(normalized)
        |> Enum.map(fn [block] -> String.trim(block) end)
      end)
      |> Enum.uniq_by(fn vt_block ->
        unfolded_vt = String.replace(vt_block, ~r/\r\n[ \t]/, "")

        case Regex.run(~r/^TZID(?:;[^:]*)?:(.*)$/m, unfolded_vt, capture: :all_but_first) do
          [tzid] -> String.upcase(String.trim(tzid, " \""))
          _ -> vt_block
        end
      end)

    vevents =
      ics_blobs
      |> Enum.flat_map(fn ics ->
        normalized = normalize_crlf(ics)

        ~r/BEGIN:VEVENT\r\n.*?END:VEVENT/s
        |> Regex.scan(normalized)
        |> Enum.map(fn [block] -> String.trim(block) end)
      end)
      |> Enum.map(&inspect_vevent_for_feed/1)
      |> Enum.reject(&is_nil/1)
      |> deduplicate_feed_vevents()

    lines =
      [
        "BEGIN:VCALENDAR",
        "VERSION:2.0",
        "PRODID:-//Thundercal//CalDAV Feed//EN",
        "CALSCALE:GREGORIAN",
        "METHOD:PUBLISH",
        "X-WR-CALNAME:Thundercal",
        "X-WR-TIMEZONE:America/Los_Angeles",
        "REFRESH-INTERVAL;VALUE=DURATION:PT15M",
        "X-PUBLISHED-TTL:PT15M"
      ] ++ vtimezones ++ vevents ++ ["END:VCALENDAR", ""]

    Enum.join(lines, "\r\n")
  rescue
    _ ->
      "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//Thundercal//CalDAV Feed//EN\r\nEND:VCALENDAR\r\n"
  catch
    :exit, _ ->
      "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//Thundercal//CalDAV Feed//EN\r\nEND:VCALENDAR\r\n"
  end

  defp normalize_crlf(str) when is_binary(str) do
    str
    |> String.replace("\r\n", "\n")
    |> String.replace("\r", "\n")
    |> String.replace("\n", "\r\n")
  end

  defp inspect_vevent_for_feed(vevent_block) do
    unfolded = String.replace(vevent_block, ~r/\r\n[ \t]/, "")

    uid = extract_simple_ical_prop(unfolded, "UID")
    status = String.upcase(extract_simple_ical_prop(unfolded, "STATUS") || "")
    rec_id = extract_simple_ical_prop(unfolded, "RECURRENCE-ID")

    cond do
      is_nil(uid) or uid == "" or uid == "ukko-subscriptions-config" ->
        nil

      # Omit standalone cancelled events from METHOD:PUBLISH so subscribed calendars remove them
      status == "CANCELLED" and is_nil(rec_id) ->
        nil

      true ->
        seq =
          case Integer.parse(extract_simple_ical_prop(unfolded, "SEQUENCE") || "0") do
            {n, _} -> n
            :error -> 0
          end

        stamp =
          extract_simple_ical_prop(unfolded, "LAST-MODIFIED") ||
            extract_simple_ical_prop(unfolded, "DTSTAMP") ||
            ""

        has_rrule = not is_nil(extract_simple_ical_prop(unfolded, "RRULE"))

        %{
          key: {uid, rec_id || ""},
          rank: {seq, stamp},
          is_master: is_nil(rec_id) and has_rrule,
          block: vevent_block
        }
    end
  end

  defp deduplicate_feed_vevents(entries) do
    best_by_key =
      Enum.reduce(entries, %{}, fn entry, acc ->
        case Map.get(acc, entry.key) do
          nil ->
            Map.put(acc, entry.key, entry)

          existing ->
            if entry.rank >= existing.rank do
              Map.put(acc, entry.key, entry)
            else
              acc
            end
        end
      end)

    # Emit master VEVENTs before RECURRENCE-ID overrides (required by Google & Apple Calendar)
    best_by_key
    |> Map.values()
    |> Enum.sort_by(fn entry -> {elem(entry.key, 0), if(entry.is_master, do: 0, else: 1), elem(entry.key, 1)} end)
    |> Enum.map(& &1.block)
  end

  defp extract_simple_ical_prop(unfolded_block, prop_name) do
    {:ok, re} = Regex.compile("^#{Regex.escape(prop_name)}(?:;[^:]*)?:(.*)$", "im")

    case Regex.run(re, unfolded_block, capture: :all_but_first) do
      [val] -> String.trim(val)
      _ -> nil
    end
  end

  @doc """
  Parses a CalDAV `<multistatus>` XML body and returns a list of parsed VEVENT maps.
  """
  def parse_multistatus_response(xml_body, start_iso \\ nil, end_iso \\ nil)
      when is_binary(xml_body) do
    xml_body
    |> FastCache.extract_xml_tag_bodies("calendar-data")
    |> Enum.flat_map(fn ics_data ->
      ICal.parse_vevents(ics_data, start_iso, end_iso)
    end)
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  @doc """
  Builds the CalDAV `calendar-query` XML payload with `<C:time-range>` when `start_iso`
  or `end_iso` are given.
  """
  def build_report_xml(start_iso, end_iso) do
    time_range_tag =
      case {non_empty(start_iso), non_empty(end_iso)} do
        {nil, nil} ->
          ""

        {s, nil} ->
          start_utc = ICal.iso8601_to_ical_utc(s)
          ~s(<C:time-range start="#{start_utc}"/>)

        {nil, e} ->
          end_utc = ICal.iso8601_to_ical_utc(e)
          ~s(<C:time-range end="#{end_utc}"/>)

        {s, e} ->
          start_utc = ICal.iso8601_to_ical_utc(s)
          end_utc = ICal.iso8601_to_ical_utc(e)
          ~s(<C:time-range start="#{start_utc}" end="#{end_utc}"/>)
      end

    """
    <?xml version="1.0" encoding="utf-8" ?>
    <C:calendar-query xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
      <D:prop>
        <D:getetag/>
        <C:calendar-data/>
      </D:prop>
      <C:filter>
        <C:comp-filter name="VCALENDAR">
          <C:comp-filter name="VEVENT">
            #{time_range_tag}
          </C:comp-filter>
        </C:comp-filter>
      </C:filter>
    </C:calendar-query>
    """
  end

  defp non_empty(nil), do: nil

  defp non_empty(str) when is_binary(str) do
    trimmed = String.trim(str)
    if trimmed == "", do: nil, else: trimmed
  end

  defp build_event_url(base_url, uid) do
    normalized_base =
      if String.ends_with?(base_url, "/"), do: base_url, else: base_url <> "/"

    clean_uid =
      uid
      |> String.trim_trailing(".ics")
      |> String.replace("@caldav-import", "_caldav-import")
      |> String.replace("/", "_")

    "#{normalized_base}#{URI.encode(clean_uid)}.ics"
  end

  defp lookup_all_event_resources_by_uid(cfg, uid) do
    escaped_uid =
      uid
      |> String.replace("&", "&amp;")
      |> String.replace("<", "&lt;")
      |> String.replace(">", "&gt;")
      |> String.replace("\"", "&quot;")

    prop_filter_xml = """
    <?xml version="1.0" encoding="utf-8" ?>
    <C:calendar-query xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
      <D:prop>
        <D:getetag/>
        <C:calendar-data/>
      </D:prop>
      <C:filter>
        <C:comp-filter name="VCALENDAR">
          <C:comp-filter name="VEVENT">
            <C:prop-filter name="UID">
              <C:text-match collation="i;octet">#{escaped_uid}</C:text-match>
            </C:prop-filter>
          </C:comp-filter>
        </C:comp-filter>
      </C:filter>
    </C:calendar-query>
    """

    case query_matching_resources_xml(cfg, prop_filter_xml, uid) do
      [_ | _] = matches ->
        matches

      [] ->
        # Fallback full REPORT scan in case the CalDAV server ignores prop-filter collation
        full_scan_xml = build_report_xml(nil, nil)
        query_matching_resources_xml(cfg, full_scan_xml, uid)
    end
  rescue
    _ -> []
  end

  defp query_matching_resources_xml(cfg, xml_body, target_uid) do
    case Req.request(
           method: "REPORT",
           url: cfg.url,
           auth: {:basic, "#{cfg.user}:#{cfg.pass}"},
           headers: [
             {"depth", "1"},
             {"content-type", "application/xml; charset=utf-8"}
           ],
           body: xml_body,
           decode_body: false,
           receive_timeout: 20_000,
           connect_options: [timeout: 10_000]
         ) do
      {:ok, %Req.Response{status: status, body: body}} when status in [200, 207] ->
        extract_uid_resources_from_multistatus(to_string(body), cfg.url, target_uid)

      _ ->
        []
    end
  end

  @doc """
  Extracts `{url, ics}` maps matching `target_uid` from a CalDAV `<multistatus>` XML string
  using pure UTF-8 binary parsing (avoiding `:xmerl` crashes on emojis or non-ASCII characters).
  """
  def extract_uid_resources_from_multistatus(xml_str, base_url, target_uid)
      when is_binary(xml_str) and is_binary(base_url) and is_binary(target_uid) do
    xml_str
    |> FastCache.extract_xml_tag_bodies("response")
    |> Enum.flat_map(fn resp_inner ->
      href =
        resp_inner
        |> FastCache.extract_xml_tag_bodies("href")
        |> List.first()
        |> to_string()
        |> String.trim()

      ics =
        resp_inner
        |> FastCache.extract_xml_tag_bodies("calendar-data")
        |> Enum.join("")

      if href != "" and String.trim(ics) != "" and ics_contains_uid?(ics, target_uid) do
        resolved = URI.merge(URI.parse(base_url), href) |> URI.to_string()
        [%{url: resolved, ics: ics}]
      else
        []
      end
    end)
    |> Enum.uniq_by(& &1.url)
  end

  defp ics_contains_uid?(ics_text, target_uid) do
    unfolded =
      ics_text
      |> normalize_crlf()
      |> String.replace(~r/\r\n[ \t]/, "")

    ~r/^UID(?:;[^:]*)?:(.*)$/im
    |> Regex.scan(unfolded, capture: :all_but_first)
    |> Enum.any?(fn [val] -> String.trim(val) == target_uid end)
  end

  defp extract_first_uid(ics_text) when is_binary(ics_text) do
    unfolded =
      ics_text
      |> normalize_crlf()
      |> String.replace(~r/\r\n[ \t]/, "")

    case Regex.run(~r/^UID(?:;[^:]*)?:(.*)$/im, unfolded, capture: :all_but_first) do
      [val] -> String.trim(val)
      _ -> nil
    end
  end

  defp build_uid_resources_index(xml_str, base_url) do
    base_uri = URI.parse(base_url)

    xml_str
    |> FastCache.extract_xml_tag_bodies("response")
    |> Enum.reduce(%{}, fn resp_inner, acc ->
      href =
        resp_inner
        |> FastCache.extract_xml_tag_bodies("href")
        |> List.first()
        |> to_string()
        |> String.trim()

      ics =
        resp_inner
        |> FastCache.extract_xml_tag_bodies("calendar-data")
        |> Enum.join("")

      uid = if href != "" and String.trim(ics) != "", do: extract_first_uid(ics), else: nil

      if is_binary(uid) and uid != "" and uid != "ukko-subscriptions-config" do
        resolved = URI.merge(base_uri, href) |> URI.to_string()
        entry = %{url: resolved, ics: ics}
        Map.update(acc, uid, [entry], fn list -> list ++ [entry] end)
      else
        acc
      end
    end)
  end

  defp write_through_upsert(nil, _resource_url, _ics_payload) do
    FastCache.invalidate_caldav()
  end

  defp write_through_upsert(uid, resource_url, ics_payload) when is_binary(uid) do
    case FastCache.get_all_caldav_resources() do
      {:ok, map} ->
        updated_map = Map.put(map, uid, [%{url: resource_url, ics: ics_payload}])
        rebuild_parsed_cache_from_resources(updated_map)

      :miss ->
        FastCache.invalidate_caldav()
    end
  end

  defp write_through_delete(uid) when is_binary(uid) do
    case FastCache.get_all_caldav_resources() do
      {:ok, map} ->
        updated_map = Map.delete(map, uid)
        rebuild_parsed_cache_from_resources(updated_map)

      :miss ->
        FastCache.invalidate_caldav()
    end
  end

  defp rebuild_parsed_cache_from_resources(resources_map) when is_map(resources_map) do
    FastCache.put_caldav_resources(resources_map)

    ics_blobs =
      resources_map
      |> Map.values()
      |> List.flatten()
      |> Enum.map(& &1.ics)

    combined_ics = build_combined_ics_from_blobs(ics_blobs)
    raw_parsed_cal = ICal.parse_calendar_data(combined_ics)
    reply_index = FastCache.get_itip_replies()
    {{_vtz, raw_vevents, _overrides} = merged_cal, _repairs} =
      ICal.merge_itip_replies_into_parsed(raw_parsed_cal, reply_index)

    parsed_calendars = if raw_vevents == [], do: [], else: [merged_cal]
    FastCache.put_direct(FastCache.caldav_key(), parsed_calendars, @caldav_soft_ttl_seconds)
  end

  defp get_config do
    url = non_empty(Application.get_env(:ukko, :thundermail_caldav_url))
    user = non_empty(Application.get_env(:ukko, :thundermail_user))
    pass = non_empty(Application.get_env(:ukko, :thundermail_pass))

    if is_nil(url) or is_nil(user) or is_nil(pass) do
      {:error, :missing_caldav_credentials}
    else
      {:ok, %{url: url, user: user, pass: pass}}
    end
  end
end
