package main

import "testing"

func TestProxyTargetHostUsesContainerIPForBridgeAndGroup(t *testing.T) {
	cases := []struct {
		name string
		mc   *managedContainer
		want string
	}{
		{
			name: "групповая сеть",
			mc:   &managedContainer{NetMode: "backend", IP: "172.21.0.2"},
			want: "172.21.0.2",
		},
		{
			name: "bridge без группы",
			mc:   &managedContainer{NetMode: "bridge", IP: "172.18.0.2"},
			want: "172.18.0.2",
		},
		{
			name: "пустой режим считается bridge",
			mc:   &managedContainer{NetMode: "", IP: "172.18.0.3"},
			want: "172.18.0.3",
		},
		{
			name: "host слушает сам",
			mc:   &managedContainer{NetMode: "host", IP: "127.0.0.1"},
			want: "127.0.0.1",
		},
		{
			name: "none без сети",
			mc:   &managedContainer{NetMode: "none", IP: "172.21.0.9"},
			want: "127.0.0.1",
		},
		{
			name: "IP ещё не назначен",
			mc:   &managedContainer{NetMode: "backend", IP: ""},
			want: "127.0.0.1",
		},
		{name: "нет контейнера", mc: nil, want: "127.0.0.1"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := proxyTargetHost(tc.mc); got != tc.want {
				t.Fatalf("proxyTargetHost() = %q, ждали %q", got, tc.want)
			}
		})
	}
}
