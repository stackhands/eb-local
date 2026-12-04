The comment checks refuse a vertical tab, a form feed, an escape, a bare carriage return, and the delete character on that line.
They refuse a control byte in a string.
A carriage return followed by a line feed ends the comment, and the next key keeps its line number.
A tab in a comment is kept.
