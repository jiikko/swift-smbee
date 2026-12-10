// Fixtures for no_child_facade_registration_outside_make (issue 152).
func childFacadeRegistrationFixtures(session: SMBSession, child: SMBClientTreeSession, owner: SMBFacadeOwner) async {
    await session.registerFacade(owner: owner, parent: facadeOwner) // expect: no_child_facade_registration_outside_make
    await session.registerFacade(owner: child.facadeOwner) // expect: no_child_facade_registration_outside_make
    // expect-next: no_child_facade_registration_outside_make
    await session.registerFacade(
        owner: owner,
        parent: facadeOwner
    )
    await session.registerFacade(owner: facadeOwner) // clean: no_child_facade_registration_outside_make
    await session.registerFacade(owner: self.facadeOwner) // clean: no_child_facade_registration_outside_make
    await harness.registerFacade(owner, parent: parent, sessionExecutor: executor) // clean: no_child_facade_registration_outside_make
    _ = "x.registerFacade(owner: o, parent: p)" // clean: no_child_facade_registration_outside_make
}
