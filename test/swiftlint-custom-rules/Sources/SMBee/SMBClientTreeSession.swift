// Fixtures for no_tree_facade_reregistration (issue 152).
func treeFacadeRegistrationFixtures(session: SMBSession, facadeOwner: SMBFacadeOwner, owner: SMBFacadeOwner) async {
    await session.registerFacade(owner: facadeOwner) // expect: no_tree_facade_reregistration
    await session.registerFacade(owner: self.facadeOwner) // expect: no_tree_facade_reregistration
    // expect-next: no_tree_facade_reregistration
    await session.registerFacade(
        owner: facadeOwner
    )
    await session.registerFacade(owner: owner, parent: facadeOwner) // clean: no_tree_facade_reregistration
    await session.registerFacade(owner: facadeOwnerOfParent) // clean: no_tree_facade_reregistration
    _ = "registerFacade(owner: facadeOwner)" // clean: no_tree_facade_reregistration
}
