{{- /*
  infra.overlay: deep-merge dict "over" onto dict "base" and return YAML.
  Unlike sprig merge/mergeOverwrite, an explicit false/0/"" in "over" wins
  (mergo treats those as empty and would keep the default). Lists replace.
  Usage: include "infra.overlay" (dict "base" $defaults "over" $service) | fromYaml
*/}}
{{- define "infra.overlay" -}}
{{- $out := deepCopy (.base | default dict) -}}
{{- range $k, $v := (.over | default dict) }}
{{- $cur := get $out $k }}
{{- if and (kindIs "map" $v) (kindIs "map" $cur) }}
{{- $_ := set $out $k (include "infra.overlay" (dict "base" $cur "over" $v) | fromYaml) }}
{{- else }}
{{- $_ := set $out $k $v }}
{{- end }}
{{- end }}
{{- toYaml $out }}
{{- end }}

{{- /* infra.hardened: "true" unless the service sets hardened: false. */}}
{{- define "infra.hardened" -}}
{{- if or (not (hasKey . "hardened")) .hardened }}true{{ end }}
{{- end }}

{{- /*
  infra.egressRule: one NetworkPolicy egress rule (YAML) from a target spec.
  Args: dict "t" <target> "root" $ "svc" <service name> "name" <target name>
*/}}
{{- define "infra.egressRule" -}}
{{- $t := .t }}
{{- $root := .root }}
{{- $to := list }}
{{- if $t.dataHost }}
{{- range $root.Values.dataHost }}
{{- $to = append $to (dict "ipBlock" (dict "cidr" .)) }}
{{- end }}
{{- end }}
{{- range ($t.cidrs | default list) }}
{{- $to = append $to (dict "ipBlock" (dict "cidr" .)) }}
{{- end }}
{{- if $t.internet }}
{{- $to = append $to (dict "ipBlock" (dict "cidr" "0.0.0.0/0" "except" $root.Values.privateCIDRs)) }}
{{- end }}
{{- if $t.namespace }}
{{- $to = append $to (dict "namespaceSelector" (dict "matchLabels" (dict "kubernetes.io/metadata.name" $t.namespace))) }}
{{- end }}
{{- if not $to }}
{{- fail (printf "service %s: egress target %q has no destination (dataHost, cidrs, internet or namespace)" .svc .name) }}
{{- end }}
{{- $ports := list }}
{{- range ($t.ports | default list) }}
{{- $ports = append $ports (dict "port" (int .) "protocol" ($t.protocol | default "TCP")) }}
{{- end }}
{{- if not $ports }}
{{- fail (printf "service %s: egress target %q has no ports" .svc .name) }}
{{- end }}
{{- toYaml (list (dict "to" $to "ports" $ports)) }}
{{- end }}
