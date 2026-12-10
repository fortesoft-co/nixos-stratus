# Grafana dashboards written in Nix: each panel is a function call, laid
# out in rows of up to 24 columns, and the whole is a JSON file for
# Grafana's provisioning. Every query goes to Prometheus (data source uid
# "prometheus", provisioned by the monitoring module).
{ lib, pkgs }:
with lib;
let
  datasource = {
    type = "prometheus";
    uid = "prometheus";
  };

  targets = imap0 (
    i: q:
    {
      inherit datasource;
      refId = elemAt [ "A" "B" "C" "D" "E" "F" "G" "H" ] i;
      expr = q.expr;
      legendFormat = q.legend or "";
    }
    // optionalAttrs (q.instant or false) {
      instant = true;
      range = false;
      format = "table";
    }
  );

  # A panel without its position: `rows` places it.
  panel =
    type:
    {
      title,
      queries,
      unit ? "short",
      width ? 6,
      height ? 8,
      min ? null,
      max ? null,
      thresholds ? null,
      description ? "",
      options ? { },
      extra ? { },
    }:
    {
      inherit type title description;
      inherit datasource;
      targets = targets queries;
      _size = {
        w = width;
        h = height;
      };
      fieldConfig = {
        defaults = {
          inherit unit;
        }
        // optionalAttrs (min != null) { inherit min; }
        // optionalAttrs (max != null) { inherit max; }
        // optionalAttrs (thresholds != null) {
          thresholds = {
            mode = "absolute";
            steps = [
              {
                color = "green";
                value = null;
              }
            ]
            ++ map (t: {
              inherit (t) color value;
            }) thresholds;
          };
          color.mode = "thresholds";
        };
        overrides = [ ];
      };
      inherit options;
    }
    // extra;
in
rec {
  # One number (or one per series), coloured by thresholds.
  stat =
    args:
    panel "stat" (
      {
        width = 4;
        height = 4;
        options = {
          reduceOptions = {
            calcs = [ "lastNotNull" ];
            fields = "";
            values = false;
          };
          colorMode = "value";
          graphMode = "area";
          textMode = "auto";
        };
      }
      // args
    );

  timeseries =
    args:
    panel "timeseries" (
      {
        options = {
          legend = {
            displayMode = "list";
            placement = "bottom";
            showLegend = true;
          };
          tooltip.mode = "multi";
        };
      }
      // args
    );

  # Horizontal bars, one per series: how full each thing is.
  bars =
    args:
    panel "bargauge" (
      {
        options = {
          orientation = "horizontal";
          displayMode = "gradient";
          reduceOptions = {
            calcs = [ "lastNotNull" ];
            fields = "";
            values = false;
          };
        };
      }
      // args
    );

  # Rows of an instant query, its labels as columns.
  table =
    args:
    panel "table" (
      {
        extra.transformations = [
          {
            id = "organize";
            options.excludeByName = {
              Time = true;
              __name__ = true;
              Value = true;
            };
          }
        ];
      }
      // args
    );

  # Lays panels out left to right, wrapping at 24 columns, and writes the
  # dashboard. `uid` stays fixed so links to it keep working.
  dashboard =
    {
      uid,
      title,
      panels,
      tags ? [ "stratus" ],
      time ? "now-24h",
    }:
    let
      place =
        acc: p:
        let
          fits = acc.x + p._size.w <= 24;
          x = if fits then acc.x else 0;
          y = if fits then acc.y else acc.y + acc.rowHeight;
          rowHeight = if fits then max acc.rowHeight p._size.h else p._size.h;
        in
        {
          inherit rowHeight;
          x = x + p._size.w;
          inherit y;
          id = acc.id + 1;
          done = acc.done ++ [
            (
              removeAttrs p [ "_size" ]
              // {
                inherit (acc) id;
                gridPos = {
                  inherit x y;
                  inherit (p._size) w h;
                };
              }
            )
          ];
        };
      laidOut =
        (foldl' place {
          x = 0;
          y = 0;
          rowHeight = 0;
          id = 1;
          done = [ ];
        } panels).done;
    in
    pkgs.writeText "${uid}.json" (
      builtins.toJSON {
        inherit uid title tags;
        editable = false;
        schemaVersion = 39;
        time = {
          from = time;
          to = "now";
        };
        refresh = "1m";
        timezone = "browser";
        panels = laidOut;
      }
    );
}
