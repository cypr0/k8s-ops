import re, sys

raw = open(sys.argv[1]).read().strip()
print('raw len:', len(raw), 'newlines:', raw.count('\n'), 'spaces:', raw.count(' '))

# Restore newlines that 1Password collapses to spaces.
# Step 1: header + space → header + newline
fixed = raw.replace('-----BEGIN OPENSSH PRIVATE KEY----- ', '-----BEGIN OPENSSH PRIVATE KEY-----\n')
# Step 2: space + footer → newline + footer (strip any extra trailing dashes)
fixed = re.sub(r' -----END OPENSSH PRIVATE KEY-----[-]*', '\n-----END OPENSSH PRIVATE KEY-----', fixed)
# Step 3: replace spaces ONLY in the base64 middle section.
# The header and footer themselves contain spaces (e.g. "BEGIN OPENSSH PRIVATE KEY")
# so we must not run replace(' ','\n') on the whole string.
parts = fixed.split('\n')
header = parts[0]
footer = parts[-1]
b64    = '\n'.join(parts[1:-1]).replace(' ', '\n')
fixed  = header + '\n' + b64 + '\n' + footer

print('fixed lines:', len(fixed.splitlines()))
print('first line:', fixed.splitlines()[0])
open(sys.argv[2], 'w').write(fixed + '\n')
