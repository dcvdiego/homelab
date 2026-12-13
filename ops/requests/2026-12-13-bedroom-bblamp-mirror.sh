# Bedroom: the new E14 lamp (light.bedroom_kajplats_e14_bblamp, paired 2026-12-06) follows the
# existing bb lamp (light.bedroom_kajplats_e14_bb_lamp). Every bedroom automation (button single/double,
# presence on/off, sleep mode) drives the old lamp only, so the new one never came on with it.
# Rather than adding the new entity to 13 places in 6 automations, one new automation copies the old
# lamp's state to the new one: off -> off, on -> on with the same brightness and colour temperature.
# Anything that moves the old lamp now moves both, including future automations. The sleep-mode
# automations keep watching the old lamp only, and the mirror's own changes carry no user_id, so they
# can't arm or disarm sleep mode. Turning the new lamp on or off by itself (app/Alexa) still works;
# it re-syncs the next time the old lamp changes.
# On docker-prod (CT 101): back up /docker/ha/automations.yaml, append automation 1790400000001,
# check the YAML still parses in the HA container.
# Idempotent: a file that already has the automation is left alone.
# Takes effect after Developer Tools -> YAML -> Reload automations (the runner has no HA token).
# Undo: pct exec 101 -- cp /docker/ha/automations.yaml.bak-20261213 /docker/ha/automations.yaml, then reload.
ssh -F "$OPS_SSH_CONFIG" pve 'pct exec 101 -- python3 -' <<'PY'
import shutil, subprocess, sys

f = "/docker/ha/automations.yaml"
bak = f + ".bak-20261213"
aid = "1790400000001"
block = """\
- id: '1790400000001'
  alias: Bedroom - new bb lamp follows bb lamp
  description: light.bedroom_kajplats_e14_bblamp copies on/off, brightness and colour
    temperature from light.bedroom_kajplats_e14_bb_lamp, so every automation, button,
    app or Alexa change to the old lamp moves both
  triggers:
  - trigger: state
    entity_id: light.bedroom_kajplats_e14_bb_lamp
    to:
    - 'on'
    - 'off'
  - trigger: state
    entity_id: light.bedroom_kajplats_e14_bb_lamp
    attribute: brightness
  - trigger: state
    entity_id: light.bedroom_kajplats_e14_bb_lamp
    attribute: color_temp_kelvin
  conditions: []
  actions:
  - if:
    - condition: state
      entity_id: light.bedroom_kajplats_e14_bb_lamp
      state: 'on'
    then:
    - action: light.turn_on
      target:
        entity_id: light.bedroom_kajplats_e14_bblamp
      data:
        brightness: "{{ state_attr('light.bedroom_kajplats_e14_bb_lamp', 'brightness') | int(255) }}"
        color_temp_kelvin: "{{ state_attr('light.bedroom_kajplats_e14_bb_lamp', 'color_temp_kelvin') | int(2700) }}"
    else:
    - action: light.turn_off
      target:
        entity_id: light.bedroom_kajplats_e14_bblamp
  mode: restart
"""

text = open(f).read()
if f"- id: '{aid}'" in text:
    print("kept: mirror automation already present")
    sys.exit(0)
if not text.endswith("\n"):
    text += "\n"
text += block

shutil.copy2(f, bak)
print(f"backup: {bak}")
tmp = f + ".new"
open(tmp, "w").write(text)
check = subprocess.run(
    ["docker", "exec", "homeassistant", "python3", "-c",
     "import yaml; d=yaml.safe_load(open('/config/automations.yaml.new')); ids=[x['id'] for x in d]; "
     "assert len(ids)==len(set(ids)), 'duplicate ids'; a={x['id']: x for x in d}['" + aid + "']; "
     "print(len(d), 'automations;', a['alias']); print(a['actions'][0]['then'][0])"],
    capture_output=True, text=True)
if check.returncode != 0:
    print("error: new file does not parse, left unchanged\n" + check.stderr)
    subprocess.run(["rm", "-f", tmp])
    sys.exit(1)
print("parsed:\n" + check.stdout.strip())
shutil.copymode(f, tmp)
subprocess.run(["mv", tmp, f], check=True)
print(f"wrote: {f}")
print("next: Developer Tools -> YAML -> Reload automations")
PY
