# Test case: an application run from a virtualenv, whose interpreter link
# points into the Python runtime (the runtime path rule keeps it valid).
import sys

print("hello from", sys.prefix, "on Python", sys.version.split()[0])
