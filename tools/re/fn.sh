# fn.sh ASM PATTERN : print the function name containing each match
awk -v pat="$2" '/^====/{f=$0} $0 ~ pat {print f " :: " $0}' "$1"
