.PHONY: all clean

all: repos

repos: repos.swift
	swiftc repos.swift -o repos

clean:
	rm -f repos
